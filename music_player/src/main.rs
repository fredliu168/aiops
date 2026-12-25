#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod controller;
mod folders;
mod song_cover;
mod song_lyrics;

use base64::{Engine, engine::general_purpose::STANDARD};
use controller::Input;
use folders::Kind;
use serde_json::{Value, json};
use std::{sync::mpsc, time::Duration};
use tao::{
    dpi::LogicalSize,
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder},
    window::WindowBuilder,
};
use wry::{DragDropEvent, WebViewBuilder};
use xingxun_music::media;

enum Ui {
    Send(Value),
    Command(Value),
}

// The webview never visits the server or receives a filesystem URL.
fn page() -> String {
    include_str!("../ui/index.html")
        .replace("/*STYLE*/", include_str!("../ui/style.css"))
        .replace("/*TURNTABLE*/", include_str!("../ui/turntable.css"))
        .replace("<!--TONEARM-->", include_str!("../ui/tonearm.svg"))
        .replace("<!--ICONS-->", include_str!("../ui/tabler.svg"))
        .replace("/*APP*/", include_str!("../ui/app.js"))
        .replace(
            "{{logo}}",
            &STANDARD.encode(include_bytes!("../ui/logo.png")),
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

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let events = EventLoopBuilder::<Ui>::with_user_event().build();
    let builder = WindowBuilder::new()
        .with_title("星巡音乐")
        .with_inner_size(LogicalSize::new(1180., 730.))
        .with_min_inner_size(LogicalSize::new(850., 555.));
    #[cfg(target_os = "macos")]
    let builder = {
        use tao::{dpi::LogicalPosition, platform::macos::WindowBuilderExtMacOS};
        builder
            .with_title_hidden(true)
            .with_titlebar_transparent(true)
            .with_fullsize_content_view(true)
            .with_traffic_light_inset(LogicalPosition::new(17., 14.))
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

    events.run(move |event, _, flow| {
        *flow = ControlFlow::Wait;
        match event {
            Event::WindowEvent {
                event: WindowEvent::CloseRequested,
                ..
            } => *flow = ControlFlow::Exit,
            Event::LoopDestroyed => {
                let _ = player.send(Input::Shutdown);
                let _ = done.recv_timeout(Duration::from_secs(2));
            }
            Event::UserEvent(Ui::Send(msg)) => {
                let _ = view.evaluate_script(&format!("window.receive({msg})"));
            }
            Event::UserEvent(Ui::Command(cmd)) => match cmd["cmd"].as_str() {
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
                Some("linkLyrics") => {
                    if let Some(id) = cmd["id"].as_u64()
                        && let Some(path) = rfd::FileDialog::new()
                            .set_parent(&window)
                            .set_title("关联歌词")
                            .add_filter("LRC 歌词", &["lrc"])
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
