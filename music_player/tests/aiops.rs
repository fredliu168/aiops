//! Starts this repository's server with a disposable FILE_ROOT, key and port.
#![cfg(unix)]
use std::{
    fs,
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    sync::atomic::{AtomicUsize, Ordering},
};
use xingxun_music::{media, remote::Client};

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
    let tmp = tempfile::tempdir().unwrap();
    let key = hex::encode(rand::random::<[u8; 32]>());
    let key_file = tmp.path().join("key");
    let root = tmp.path().join("files");
    fs::write(&key_file, &key).unwrap();
    fs::create_dir_all(root.join("专辑")).unwrap();
    for n in 0..105 {
        fs::write(root.join(format!("file-{n}.txt")), []).unwrap();
    }
    fs::write(root.join(".隐藏.mp3"), [1]).unwrap();
    fs::write(root.join("empty.wav"), []).unwrap();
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
    let client = Client::new(&format!("http://{addr}"), &key).unwrap();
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
    let track = media::read_track(file.path().into()).unwrap();
    assert!(track.duration > 260.0);
}
