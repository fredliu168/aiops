//! Starts this repository's server with a disposable FILE_ROOT, key and port.
#![cfg(unix)]
use image::{
    ExtendedColorType, ImageEncoder, RgbImage,
    codecs::png::{CompressionType, FilterType, PngEncoder},
};
use std::{
    fs,
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicUsize, Ordering},
};
use xingxun_music::{lyrics, media, remote::Client};

struct Server(Child);
impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
#[ignore = "先在仓库根目录 cargo build --locked，再执行此联调测试"]
fn read_music_from_aiops() {
    check_music(false);
}

#[test]
#[ignore = "需要仓库根目录的调试版服务端、Node.js 和 OpenSSL"]
fn read_music_from_self_signed_aiops() {
    check_music(true);
}

struct HttpsProxy(Child);
impl Drop for HttpsProxy {
    fn drop(&mut self) {
        // 关闭标准输入，让测试代理退出并清理临时证书。
        self.0.stdin.take();
        let _ = self.0.wait();
    }
}

fn check_music(https: bool) {
    let tmp = tempfile::tempdir().unwrap();
    let key = hex::encode(rand::random::<[u8; 32]>());
    let key_file = tmp.path().join("key");
    let root = tmp.path().join("files");
    fs::write(&key_file, &key).unwrap();
    fs::create_dir_all(root.join("专辑")).unwrap();
    for n in 0..105 {
        fs::write(root.join(format!("file-{n}.txt")), []).unwrap();
        fs::write(root.join(format!("专辑/file-{n}.txt")), []).unwrap();
    }
    fs::write(root.join(".隐藏.mp3"), [1]).unwrap();
    fs::write(root.join("empty.wav"), []).unwrap();
    fs::write(root.join("无声 - 测试.lrc"), "父目录占位").unwrap();
    fs::write(root.join("专辑/无关.lrc"), "其他文件占位").unwrap();
    let name = "专辑/无声 - 测试.wav";
    // A mono 16-bit PCM file crossing the server's 4 MiB boundary.
    let n: u32 = 4 * 1024 * 1024 + 1024;
    let mut wav = b"RIFF".to_vec();
    wav.extend_from_slice(&(36 + n).to_le_bytes());
    wav.extend_from_slice(
        b"WAVEfmt \x10\0\0\0\x01\0\x01\0\x40\x1f\0\0\x80\x3e\0\0\x02\0\x10\0data",
    );
    wav.extend_from_slice(&n.to_le_bytes());
    wav.resize(n as usize + 44, 0);
    fs::write(root.join(name), &wav).unwrap();

    let mut server = Server(
        Command::new("../target/debug/xingxun-aiops")
            .env("LISTEN", "127.0.0.1:0")
            .env("KEY_FILE", &key_file)
            .env("FILE_ROOT", &root)
            .env("BROWSE_HOME", &root)
            .env("PLAYGROUND_DB", tmp.path().join("test.db"))
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let addr = BufReader::new(server.0.stderr.take().unwrap())
        .lines()
        .map_while(Result::ok)
        .find_map(|s| {
            s.strip_prefix("Client API listening on ")
                .map(str::to_owned)
        })
        .unwrap();
    let mut proxy;
    let client = if https {
        proxy = HttpsProxy(
            Command::new("node")
                .args(["../tests/with-self-signed-https.mjs", &addr, "node", "-e"])
                .arg("console.log(process.env.TEST_HTTPS_URL); process.stdin.resume()")
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let mut url = String::new();
        BufReader::new(proxy.0.stdout.take().unwrap())
            .read_line(&mut url)
            .unwrap();
        let url = url.trim();
        assert!(url.starts_with("https://127.0.0.1:"));
        let check_strict = || {
            let strict = Client::new(url, &key).unwrap();
            let error = strict.list("", false, &|| false).err().unwrap();
            assert!(error.contains("证书"), "{error}");
        };
        check_strict();
        let client = Client::with_certificate_policy(url, &key, true).unwrap();
        assert_eq!(client.list("", false, &|| false).unwrap().folders, ["专辑"]);
        let wrong = Client::with_certificate_policy(url, &"00".repeat(32), true).unwrap();
        let error = wrong.list("", false, &|| false).err().unwrap();
        assert!(error.contains("认证失败"), "{error}");
        check_strict();
        client
    } else {
        Client::new(&format!("http://{addr}"), &key).unwrap()
    };
    let items = client.list("", false, &|| false).unwrap();
    assert_eq!(items.folders, ["专辑"]);
    assert!(items.songs.is_empty());
    assert_eq!(client.list("", true, &|| false).unwrap().songs, [name]);
    let calls = AtomicUsize::new(0);
    let file = client
        .download_in(name, tmp.path(), &|_, _| {
            calls.fetch_add(1, Ordering::Relaxed);
            true
        })
        .unwrap();
    assert_eq!(calls.load(Ordering::Relaxed), 2);
    assert_eq!(fs::read(file.path()).unwrap(), wav);
    check_upload(&client, &root, &wav);
    let track = media::read_track_as(file.path(), name.as_ref()).unwrap();
    assert!(track.duration > 260.0);

    assert!(client.lyrics(&track, &|| false).unwrap().is_empty());
    assert_eq!(client.lyrics(&track, &|| true).unwrap_err(), "已取消");
    check_lrc_upload(&client, &root, &track);

    let enhanced = root.join("专辑/无声 - 测试.elrc");
    fs::write(&enhanced, "[00:01]甲<00:01.25>乙<00:01.80>").unwrap();
    assert!(!client.save_lrc(&track, b"[00:00]new", &|| false).unwrap());
    let lines = client.lyrics(&track, &|| false).unwrap();
    assert_eq!(lines[0].text, "甲乙");
    assert_eq!(lines[0].words[1].start, 1.25);
    assert_eq!(lines[0].words[1].end, Some(1.8));
    fs::remove_file(enhanced).unwrap();

    // 超出上限的同名文件不应被下载，也不应阻碍查找其他候选。
    let sidecar = root.join("专辑/无声 - 测试.lrc");
    fs::File::create(&sidecar)
        .unwrap()
        .set_len(lyrics::MAX_BYTES as u64 + 1)
        .unwrap();
    assert!(!client.save_lrc(&track, b"[00:00]new", &|| false).unwrap());
    assert_eq!(
        sidecar.metadata().unwrap().len(),
        lyrics::MAX_BYTES as u64 + 1
    );
    fs::write(root.join("专辑/测试.LRC"), "[00:01.50]标题匹配占位").unwrap();
    let lines = client.lyrics(&track, &|| false).unwrap();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0].time, Some(1.5));
    assert_eq!(lines[0].text, "标题匹配占位");

    fs::write(sidecar, "[00:02.25]精确匹配占位").unwrap();
    let lines = client.lyrics(&track, &|| false).unwrap();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0].time, Some(2.25));
    assert_eq!(lines[0].text, "精确匹配占位");

    let fallback = root.join("专辑/cover.jpg");
    let exact = root.join("专辑/无声 - 测试.png");
    // 不向上查找封面，不读取目录中的无关图片。
    RgbImage::new(16, 16).save(root.join("cover.jpg")).unwrap();
    RgbImage::new(16, 16)
        .save(root.join("专辑/无关.png"))
        .unwrap();
    assert!(client.cover(&track, &|| false).unwrap().is_none());
    assert_eq!(client.cover(&track, &|| true).unwrap_err(), "已取消");

    // 空音频不计入可播放曲目，单曲目录仍可使用通用图片。
    fs::write(root.join("专辑/空.wav"), []).unwrap();
    RgbImage::new(32, 32).save(&fallback).unwrap();
    let fallback_image = media::thumbnail(&fs::read(&fallback).unwrap()).unwrap();
    fs::File::create(&exact)
        .unwrap()
        .set_len(media::MAX_COVER_BYTES + 1)
        .unwrap();
    assert_eq!(
        client.cover(&track, &|| false).unwrap().unwrap(),
        fallback_image
    );
    fs::write(&exact, b"invalid image").unwrap();
    assert_eq!(
        client.cover(&track, &|| false).unwrap().unwrap(),
        fallback_image
    );

    // 两首不同专辑的音频分布在第一页和第二页，均不应使用通用封面。
    let other_name = "专辑/001.WAV";
    fs::write(root.join(other_name), &wav).unwrap();
    RgbImage::new(24, 24)
        .save(root.join("专辑/front.png"))
        .unwrap();
    let mut other = media::read_track_as(file.path(), other_name.as_ref()).unwrap();
    other.album = "另一张专辑".into();
    assert!(client.cover(&track, &|| false).unwrap().is_none());
    assert!(client.cover(&other, &|| false).unwrap().is_none());
    let mut album_track = track.clone();
    album_track.album = "专辑".into();
    assert_eq!(
        client.cover(&album_track, &|| false).unwrap().unwrap(),
        fallback_image
    );

    // 明确匹配专辑名或音频文件名的图片仍然有效。
    let album_art = root.join("专辑/另一张专辑.jpg");
    RgbImage::new(48, 48).save(&album_art).unwrap();
    assert_eq!(
        client.cover(&other, &|| false).unwrap().unwrap(),
        media::thumbnail(&fs::read(album_art).unwrap()).unwrap()
    );
    assert!(client.cover(&track, &|| false).unwrap().is_none());

    // 生成跨越 4 MiB 分块边界的合法 PNG。
    let mut png = Vec::new();
    PngEncoder::new_with_quality(
        &mut png,
        CompressionType::Uncompressed,
        FilterType::NoFilter,
    )
    .write_image(
        &vec![255; 4 * 1024 * 1024],
        1024,
        1024,
        ExtendedColorType::Rgba8,
    )
    .unwrap();
    assert!(png.len() > 4 * 1024 * 1024);
    fs::write(exact, &png).unwrap();
    let cover = client.cover(&track, &|| false).unwrap().unwrap();
    assert_eq!(cover, media::thumbnail(&png).unwrap());
    assert_ne!(cover, fallback_image);
    assert_eq!(
        client.list("专辑", false, &|| false).unwrap().songs,
        [other_name, name]
    );
}

fn check_lrc_upload(client: &Client, root: &std::path::Path, track: &media::Track) {
    let sidecar = root.join("专辑/无声 - 测试.lrc");
    let first = "[00:00.10]测试甲\n".as_bytes();
    let second = "[00:00.20]测试乙\n".as_bytes();
    assert_eq!(
        client.save_lrc(track, first, &|| true).unwrap_err(),
        "已取消"
    );
    for path in ["../曲目.wav", "专辑/无关.lrc", "专辑/已移除.wav"] {
        let mut invalid = track.clone();
        invalid.path = path.into();
        assert!(client.save_lrc(&invalid, first, &|| false).is_err());
    }
    assert!(!root.join("专辑/已移除.lrc").exists());
    assert!(client.save_lrc(track, &[], &|| false).is_err());
    assert!(
        client
            .save_lrc(track, &vec![b'x'; lyrics::MAX_BYTES + 1], &|| false)
            .is_err()
    );

    // 原有候选即使不可读，也不能在旁边新增优先级更高的同名歌词。
    let empty = root.join("专辑/测试.LRC");
    fs::write(&empty, []).unwrap();
    assert!(!client.save_lrc(track, first, &|| false).unwrap());
    fs::remove_file(empty).unwrap();
    let folder = root.join("专辑/无声 - 测试.YrC");
    fs::create_dir(&folder).unwrap();
    assert!(!client.save_lrc(track, first, &|| false).unwrap());
    fs::remove_dir(folder).unwrap();
    assert!(!sidecar.exists());

    // 两个播放器同时完成识别时只能新建一次，重复上传不能改动先前的结果。
    let (a, b) = std::thread::scope(|scope| {
        let a = scope.spawn(|| client.save_lrc(track, first, &|| false).unwrap());
        let b = client.save_lrc(track, second, &|| false).unwrap();
        (a.join().unwrap(), b)
    });
    assert_ne!(a, b);
    let saved = if a { first } else { second };
    assert!(!client.save_lrc(track, b"[00:00]new", &|| false).unwrap());
    assert_eq!(fs::read(&sidecar).unwrap(), saved);
    assert!(
        client
            .lyrics_except(track, Some(saved), &|| false)
            .unwrap()
            .is_empty()
    );
    let alternate = sidecar.with_extension("elrc");
    fs::write(&alternate, "[00:00.10]校订").unwrap();
    assert_eq!(
        client.lyrics_except(track, Some(saved), &|| false).unwrap()[0].text,
        "校订"
    );
    fs::remove_file(alternate).unwrap();
    assert_eq!(
        client.lyrics(track, &|| false).unwrap()[0].text,
        lyrics::decode(saved)[0].text
    );
    assert_eq!(
        fs::read_to_string(root.join("无声 - 测试.lrc")).unwrap(),
        "父目录占位"
    );
    fs::remove_file(sidecar).unwrap();
}

fn check_upload(client: &Client, root: &std::path::Path, wav: &[u8]) {
    use std::io::Cursor;
    let dir = client.create_folder("", "上传", &|| false).unwrap();
    assert!(client.create_folder("", "../非法", &|| false).is_err());
    let path = format!("{dir}/音乐.wav");
    let progress = |_: &str, _: u64, _: u64| true;
    assert!(
        client
            .upload_verified(&path, &mut Cursor::new(wav), &|stage, n, _| stage != "上传"
                || n == 0)
            .is_err()
    );
    let hash = client
        .upload_verified(&path, &mut Cursor::new(wav), &progress)
        .unwrap();
    assert_eq!(
        client
            .upload_verified(&path, &mut Cursor::new(wav), &progress)
            .unwrap(),
        hash
    );
    assert!(
        client
            .upload_verified(&path, &mut Cursor::new(vec![42; wav.len()]), &progress)
            .is_err()
    );
    assert_eq!(fs::read(root.join(&path)).unwrap(), wav);
    assert!(
        client
            .verify_remote(&path, &"00".repeat(32), &progress)
            .is_err()
    );
    let track = media::read_track_as(&root.join(&path), path.as_ref()).unwrap();
    let data = b"{}";
    client
        .upload_verified("上传/音乐.comments.json", &mut Cursor::new(data), &progress)
        .unwrap();
    assert_eq!(
        client.song_comments(&track, &|| false).unwrap().unwrap(),
        data
    );
    fs::remove_dir_all(root.join(dir)).unwrap();
}
