#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod analysis;
mod comments;
mod controller;
mod folders;
mod local_comments;
mod models;
mod song_cover;
mod song_lyrics;
mod tempo;
mod transcribe;
mod vocals;

use base64::{Engine, engine::general_purpose::STANDARD};
use controller::Input;
use folders::Kind;
use serde_json::{Value, json};
use std::{sync::mpsc, time::Duration};
use tao::{
    dpi::LogicalSize,
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder},
    window::{Window, WindowBuilder},
};
use wry::{DragDropEvent, WebView, WebViewBuilder};
use xingxun_music::media;

enum Ui {
    Send(Value),
    Command(Value),
}

// The webview never visits the server or receives a filesystem URL.
fn page() -> String {
    include_str!("../ui/index.html")
        .replace("/*STYLE*/", include_str!("../ui/style.css"))
        .replace("/*COMMENTS_STYLE*/", include_str!("../ui/comments.css"))
        .replace("/*COMMENTS*/", include_str!("../ui/comments.js"))
        .replace("/*PORTABLE_STYLE*/", include_str!("../ui/portable.css"))
        .replace("/*PORTABLE*/", include_str!("../ui/portable.js"))
        .replace("/*TURNTABLE*/", include_str!("../ui/turntable.css"))
        .replace("<!--TONEARM-->", include_str!("../ui/tonearm.svg"))
        .replace("<!--HEADSET-->", include_str!("../ui/headset.svg"))
        .replace("<!--ICONS-->", include_str!("../ui/tabler.svg"))
        .replace("/*APP*/", include_str!("../ui/app.js"))
        .replace("/*TRANSFERS*/", include_str!("../ui/transfers.js"))
        .replace("/*KARAOKE*/", include_str!("../ui/karaoke.js"))
        .replace(
            "<!--LOGO-->",
            include_str!("../Preview/TurntableSilverFlat.svg"),
        )
        .replace(
            "{{morning}}",
            &STANDARD.encode(include_bytes!("../ui/morning.jpg")),
        )
        .replace(
            "{{night}}",
            &STANDARD.encode(include_bytes!("../ui/night.jpg")),
        )
        .replace("{{os}}", std::env::consts::OS)
        .replace(
            "{{portable}}",
            &STANDARD.encode(include_bytes!("../ui/portable.webp")),
        )
        .replace(
            "{{graphite}}",
            &STANDARD.encode(include_bytes!("../ui/graphite.webp")),
        )
        .replace(
            "{{earbuds}}",
            &STANDARD.encode(include_bytes!("../ui/earbuds.png")),
        )
}

#[cfg(target_os = "macos")]
fn menu() -> muda::Result<muda::Menu> {
    use muda::{Menu, PredefinedMenuItem as Item, Submenu};
    let menu = Menu::with_items(&[
        &Submenu::with_items(
            "星巡音乐",
            true,
            &[
                &Item::hide(Some("隐藏星巡音乐")),
                &Item::quit(Some("退出星巡音乐")),
            ],
        )?,
        &Submenu::with_items(
            "编辑",
            true,
            &[
                &Item::undo(Some("撤销")),
                &Item::redo(Some("重做")),
                &Item::separator(),
                &Item::cut(Some("剪切")),
                &Item::copy(Some("复制")),
                &Item::paste(Some("粘贴")),
                &Item::select_all(Some("全选")),
            ],
        )?,
        &Submenu::with_items(
            "窗口",
            true,
            &[
                &Item::minimize(Some("最小化")),
                &Item::close_window(Some("关闭窗口")),
            ],
        )?,
    ])?;
    menu.init_for_nsapp();
    Ok(menu)
}

const LIBRARY_MIN: LogicalSize<f64> = LogicalSize::new(850., 555.);
const COMPACT_MIN: LogicalSize<f64> = LogicalSize::new(246., 410.);

fn compact_size(library_height: f64) -> LogicalSize<f64> {
    // 收起后按曲库高度的 80% 显示，保持机身约 3:5 的比例。
    let height = (library_height * 0.8)
        .round()
        .clamp(COMPACT_MIN.height, 504.);
    LogicalSize::new((height * 3. / 5.).round(), height)
}

fn resize_player(
    window: &Window,
    view: &WebView,
    compact: bool,
    saved: &mut Option<LogicalSize<f64>>,
) {
    // 全屏和最大化时只切换页面布局，恢复普通窗口时再处理尺寸。
    if compact == saved.is_some() || window.fullscreen().is_some() || window.is_maximized() {
        return;
    }
    let scale = window.scale_factor();
    let inner = window.inner_size().to_logical::<f64>(scale);
    let (mut size, min) = if let Some(previous) = saved.take() {
        (previous, LIBRARY_MIN)
    } else {
        // 保存逻辑尺寸，跨屏切换缩放比例后仍能恢复。
        *saved = Some(inner);
        (compact_size(inner.height), COMPACT_MIN)
    };
    // 收起后可能已拖至另一块屏幕或屏幕边缘，尽量保持窗口左上角不动。
    if let Some(screen) = window.current_monitor() {
        let bounds = screen.size().to_logical::<f64>(scale);
        let outer = window.outer_size().to_logical::<f64>(scale);
        let width = bounds.width - (outer.width - inner.width);
        let height = bounds.height - (outer.height - inner.height);
        size.width = size.width.min(width).max(min.width);
        size.height = size.height.min(height).max(min.height);
        if let Ok(pos) = window.outer_position() {
            let origin = screen.position().to_logical::<f64>(scale);
            let mut point = pos.to_logical::<f64>(scale);
            point.x = point
                .x
                .clamp(origin.x, origin.x + (width - size.width).max(0.));
            point.y = point
                .y
                .clamp(origin.y, origin.y + (height - size.height).max(0.));
            if point.to_physical::<i32>(scale) != pos {
                window.set_outer_position(point);
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        use tao::platform::macos::WindowExtMacOS;
        window.set_resizable(!compact);
        window.set_decorations(!compact);
        // 系统投影会在透明机身外额外描一圈黑线。
        window.set_has_shadow(!compact);
        if compact {
            window.set_minimizable(true);
            window.set_closable(true);
        } else {
            // tao 切换装饰时会重建样式掩码，需重新覆盖标题栏。
            window.set_fullsize_content_view(true);
            window.set_titlebar_transparent(true);
            window.set_title("星巡音乐");
        }
        // tao 更改样式会将键盘焦点交还给父视图。
        let _ = view.focus();
    }
    window.set_min_inner_size(Some(min));
    window.set_inner_size(size);
    let active = compact && cfg!(target_os = "macos");
    let _ = view.evaluate_script(&format!(
        "window.receive({{event:'compactWindow',active:{active}}})"
    ));
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let events = EventLoopBuilder::<Ui>::with_user_event().build();
    let builder = WindowBuilder::new()
        .with_title("星巡音乐")
        .with_inner_size(LogicalSize::new(1180., 730.))
        .with_min_inner_size(LIBRARY_MIN);
    #[cfg(target_os = "macos")]
    let builder = {
        use tao::platform::macos::WindowBuilderExtMacOS;
        // 使用系统默认交通灯位置。tao 的自定义 inset 在无边框重绘时也会查找标题栏按钮。
        builder
            .with_transparent(true)
            .with_title_hidden(true)
            .with_titlebar_transparent(true)
            .with_fullsize_content_view(true)
    };
    let window = builder.build(&events)?;
    #[cfg(target_os = "macos")]
    let _menu = menu()?;
    let save_path = dirs::data_local_dir()
        .ok_or("无法确定本机应用数据目录")?
        .join("com.xingxun.music/library.json");
    let proxy = events.create_proxy();
    let (closed, done) = mpsc::channel();
    let player = controller::start(save_path, move |message| {
        if message["event"] == "closed" {
            let _ = closed.send(());
        } else {
            let _ = proxy.send_event(Ui::Send(message));
        }
    });
    let ipc = events.create_proxy();
    let drag = events.create_proxy();
    let importer = player.clone();
    let builder = WebViewBuilder::new()
        .with_transparent(cfg!(target_os = "macos"))
        .with_html(page())
        .with_devtools(false)
        .with_navigation_handler(|url| url == "about:blank")
        .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny)
        .with_ipc_handler(move |request| {
            if let Ok(value) = serde_json::from_str(request.body()) {
                let _ = ipc.send_event(Ui::Command(value));
            }
        })
        .with_drag_drop_handler(move |event| {
            let active = match event {
                DragDropEvent::Enter { .. } => true,
                DragDropEvent::Leave => false,
                DragDropEvent::Drop { paths, .. } => {
                    let _ = importer.send(Input::Import(paths));
                    false
                }
                _ => return true,
            };
            let _ = drag.send_event(Ui::Send(json!({"event":"drag", "active":active})));
            true
        });

    #[cfg(any(target_os = "macos", windows))]
    let view = builder.build(&window)?;
    #[cfg(not(any(target_os = "macos", windows)))]
    let view = {
        use tao::platform::unix::WindowExtUnix;
        use wry::WebViewBuilderExtUnix;
        builder.build_gtk(window.default_vbox().ok_or("无法创建播放器窗口")?)?
    };

    let mut compact = false;
    let mut saved_size = None;
    events.run(move |event, _, flow| {
        *flow = ControlFlow::Wait;
        match event {
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => *flow = ControlFlow::Exit,
            Event::WindowEvent {
                event: WindowEvent::Resized(_),
                ..
            } => resize_player(&window, &view, compact, &mut saved_size),
            Event::LoopDestroyed => {
                let _ = player.send(Input::Shutdown);
                let _ = done.recv_timeout(Duration::from_secs(2));
            }
            Event::UserEvent(Ui::Send(msg)) => {
                let _ = view.evaluate_script(&format!("window.receive({msg})"));
            }
            Event::UserEvent(Ui::Command(cmd)) => match cmd["cmd"].as_str() {
                Some("compact") => {
                    compact = cmd["enabled"] == true;
                    resize_player(&window, &view, compact, &mut saved_size);
                }
                Some("minimizeWindow") => window.set_minimized(true),
                Some("closeWindow") => *flow = ControlFlow::Exit,
                Some("dragWindow") => {
                    let _ = window.drag_window();
                }
                Some("pickAssetFolder") => {
                    if let Some(kind) = Kind::parse(&cmd)
                        && let Some(path) = rfd::FileDialog::new()
                            .set_parent(&window)
                            .set_title(kind.title())
                            .pick_folder()
                    {
                        let _ = player.send(Input::AssetFolder(kind, path));
                    }
                }
                Some("pickCommentFile") => {
                    if let Some(path) = rfd::FileDialog::new()
                        .set_parent(&window)
                        .set_title("选择本地评论库")
                        .add_filter("SQLite 评论库", &["sqlite", "sqlite3", "db"])
                        .pick_file()
                    {
                        let _ = player.send(Input::CommentFile(path));
                    }
                }
                Some("linkLyrics") => {
                    if let Some(id) = cmd["id"].as_u64()
                        && let Some(path) = rfd::FileDialog::new()
                            .set_parent(&window)
                            .set_title("关联歌词")
                            .add_filter("歌词", &["lrc", "elrc", "yrc"])
                            .pick_file()
                    {
                        let _ = player.send(Input::LinkLyrics(id, path));
                    }
                }
                Some("pick") => {
                    let dialog = rfd::FileDialog::new().set_parent(&window);
                    let paths = if cmd["folder"] == true {
                        dialog.set_title("选择音乐文件夹").pick_folders()
                    } else {
                        dialog
                            .set_title("添加本地音乐")
                            .add_filter("音乐", media::EXTENSIONS)
                            .pick_files()
                    };
                    if let Some(paths) = paths {
                        let _ = player.send(Input::Import(paths));
                    }
                }
                _ => {
                    let _ = player.send(Input::Cmd(cmd));
                }
            },
            _ => {}
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_player_fits_small_windows_and_caps_the_default_size() {
        assert_eq!(compact_size(400.), COMPACT_MIN);
        assert_eq!(
            compact_size(LIBRARY_MIN.height),
            LogicalSize::new(266., 444.)
        );
        assert_eq!(compact_size(730.), LogicalSize::new(302., 504.));
        assert_eq!(compact_size(1080.), compact_size(730.));
    }
}
