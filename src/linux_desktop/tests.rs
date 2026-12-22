use super::*;
use openh264::nal_units;
use tokio::io::{AsyncBufReadExt, BufReader};
use x11rb::protocol::xproto::{CreateWindowAux, KeyButMask, WindowClass};

#[test]
fn linux_tickets_are_distinct_from_mac_and_negotiate_h264() {
    let Operation::MacDesktop(mac) = serde_json::from_str(r#"{"op":"macdesktop"}"#).unwrap() else {
        panic!("Mac request")
    };
    assert!(mac.issue("macos").is_err());
    let ticket =
        native_desktop::ticket(Some(1280), Some(720), Some(30), Some("h264".into()), true).unwrap();
    assert_eq!(ticket["protocol"], "linuxdesktop.aesgcm.v1");
    assert_eq!(ticket["codec"], "h264");
    assert_eq!(ticket["fps"], 30);
}

// Start a private X server. Never inject test input into the user's DISPLAY.
#[tokio::test]
async fn xvfb_captures_idle_idr_and_releases_held_input() -> Result<()> {
    let mut server = match tokio::process::Command::new("Xvfb")
        .args([
            "-displayfd",
            "1",
            "-nolisten",
            "tcp",
            "-screen",
            "0",
            "640x480x24",
        ])
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(server) => server,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
    };
    let mut output = BufReader::new(server.stdout.take().unwrap()).lines();
    let number: u16 = tokio::time::timeout(Duration::from_secs(5), output.next_line())
        .await??
        .ok_or("Xvfb did not start")?
        .parse()?;
    let display = format!(":{number}");
    let (observer, screen) = RustConnection::connect(Some(&display))?;
    let root = observer.setup().roots[screen].root;
    let held = || -> Result<(bool, bool)> {
        let pointer = observer.query_pointer(root)?.reply()?;
        assert_eq!((pointer.root_x, pointer.root_y), (639, 0));
        let right = u16::from(pointer.mask) & u16::from(KeyButMask::BUTTON3) != 0;
        let keys = observer.query_keymap()?.reply()?.keys;
        Ok((right, keys[38 / 8] & (1 << (38 % 8)) != 0))
    };
    let settings = SessionSettings::resolve(Some(320), Some(240), Some(15), Some("h264"))?;
    let (tx, inputs) = mpsc::sync_channel(8);
    let (frames, mut rx) = tokio::sync::mpsc::channel(1);
    let worker = thread::spawn(move || capture(Some(&display), settings, inputs, &frames));
    let hello = receive(&mut rx).await?;
    assert_eq!(hello[0], 1);
    let hello: Value = serde_json::from_slice(&hello[1..])?;
    assert_eq!(hello["platform"], "linux");
    assert_eq!(hello["codec"], "h264");
    assert_eq!(hello["accessibility"], true);
    assert_eq!(hello["textPaste"], true);
    let first = receive(&mut rx).await?;
    assert_eq!(&first[..13], &[4, 0, 0, 0, 1, 0, 0, 1, 64, 0, 0, 0, 240]);
    assert!(
        tokio::time::timeout(Duration::from_millis(200), rx.recv())
            .await
            .is_err()
    );
    let text = "中文 / café — 🚀\n".repeat(512);
    tx.send(Input::Paste {
        text: text.clone(),
        shift: false,
    })?;
    tx.send(Input::Pointer {
        x: 1.5,
        y: -1.0,
        b: 2,
    })?;
    tx.send(Input::Key {
        code: 38,
        down: true,
    })?;
    tx.send(Input::Keyframe)?;
    let next = receive(&mut rx).await?;
    assert!(nal_units(&next[13..]).any(|n| n[3] & 31 == 5));
    // Ask for the selection from another X11 client while the desktop is idle.
    let atom =
        |name: &[u8]| -> Result<u32> { Ok(observer.intern_atom(false, name)?.reply()?.atom) };
    let selection = atom(b"CLIPBOARD")?;
    let utf8 = atom(b"UTF8_STRING")?;
    let property = atom(b"TEST_PASTE")?;
    let window = observer.generate_id()?;
    observer
        .create_window(
            0,
            window,
            root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_ONLY,
            0,
            &CreateWindowAux::new(),
        )?
        .check()?;
    observer
        .convert_selection(window, selection, utf8, property, x11rb::CURRENT_TIME)?
        .check()?;
    tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if let Some(Event::SelectionNotify(reply)) = observer.poll_for_event()? {
                assert_eq!(reply.property, property);
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Ok::<_, x11rb::errors::ConnectionError>(())
    })
    .await??;
    let pasted = observer
        .get_property(true, window, property, utf8, 0, 65536)?
        .reply()?;
    assert_eq!(pasted.value, text.as_bytes());
    assert_eq!(held()?, (true, true));
    drop(rx);
    drop(tx);
    worker.join().unwrap()?;
    assert_eq!(held()?, (false, false));
    assert_eq!(
        observer.get_selection_owner(selection)?.reply()?.owner,
        x11rb::NONE
    );
    server.kill().await?;
    Ok(())
}

async fn receive(rx: &mut tokio::sync::mpsc::Receiver<Vec<u8>>) -> Result<Vec<u8>> {
    Ok(tokio::time::timeout(Duration::from_secs(5), rx.recv())
        .await?
        .ok_or("capture ended")?)
}
