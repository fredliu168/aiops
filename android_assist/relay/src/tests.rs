use super::*;
use futures_util::StreamExt;
use tokio::net::{TcpListener, TcpStream};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Error, Message as Packet, client::IntoClientRequest},
};

type Client = WebSocketStream<MaybeTlsStream<TcpStream>>;
const KEY: &str = "a random test key for the relay only";

async fn server() -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    tokio::spawn(async move { axum::serve(listener, app(KEY)).await.unwrap() });
    format!("ws://{address}/ws")
}

async fn send_json(client: &mut Client, value: Value) {
    client.send(Packet::text(value.to_string())).await.unwrap();
}

async fn receive(client: &mut Client) -> Packet {
    timeout(Duration::from_secs(3), client.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap()
}

async fn receive_json(client: &mut Client) -> Value {
    serde_json::from_str(receive(client).await.to_text().unwrap()).unwrap()
}

async fn open(url: &str, hello: Value) -> Client {
    let (mut client, _) = connect_async(url).await.unwrap();
    send_json(&mut client, hello).await;
    client
}

async fn invite(url: &str) -> (Client, String) {
    let mut helper = open(url, json!({"type":"create","name":" 小林 ","key":KEY})).await;
    let invitation = receive_json(&mut helper).await;
    assert_eq!(invitation["type"], "invite");
    assert_eq!(invitation["expiresIn"], 300);
    let code = invitation["code"].as_str().unwrap();
    assert_eq!(code.len(), 8);
    assert!(code.bytes().all(|v| v.is_ascii_digit()));
    (helper, code.into())
}

async fn pair(url: &str) -> (Client, Client) {
    let (mut helper, code) = invite(url).await;
    let join = json!({"type":"join","code":code});
    let mut phone = open(url, join.clone()).await;
    assert_eq!(receive_json(&mut helper).await, json!({"type":"paired"}));
    assert_eq!(
        receive_json(&mut phone).await,
        json!({"type":"request","name":"小林"})
    );
    let mut replay = open(url, join).await;
    assert_eq!(receive_json(&mut replay).await["type"], "error");
    (helper, phone)
}

async fn approve(helper: &mut Client, phone: &mut Client, control: bool, point: bool) {
    let ready = json!({"type":"ready","control":control,"point":point});
    send_json(phone, ready.clone()).await;
    assert_eq!(receive_json(helper).await, ready);
}

#[tokio::test]
async fn verifies_credentials_origin_and_canceled_codes() {
    let url = server().await;
    let mut request = url.as_str().into_client_request().unwrap();
    request
        .headers_mut()
        .insert(header::ORIGIN, "https://other.example".parse().unwrap());
    let Err(Error::Http(response)) = connect_async(request).await else {
        panic!("accepted foreign origin")
    };
    assert_eq!(response.status(), StatusCode::FORBIDDEN);
    for hello in [
        json!({"type":"create","name":"小林","key":"incorrect"}),
        json!({"type":"create","name":" ","key":KEY}),
        json!({"type":"create","name":"a".repeat(25),"key":KEY}),
        json!({"type":"join","code":"invalid"}),
    ] {
        let mut client = open(&url, hello).await;
        assert_eq!(receive_json(&mut client).await["type"], "error");
    }
    let (mut helper, code) = invite(&url).await;
    send_json(&mut helper, json!({"type":"stop"})).await;
    assert_eq!(receive_json(&mut helper).await["type"], "ended");
    let mut phone = open(&url, json!({"type":"join","code":code})).await;
    assert_eq!(receive_json(&mut phone).await["type"], "error");
}

#[tokio::test]
async fn consent_then_screen_gestures_and_immediate_stop() {
    let (mut helper, mut phone) = pair(&server().await).await;
    let frame = Packet::binary(vec![0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9]);
    send_json(&mut helper, json!({"type":"home"})).await;
    phone.send(frame.clone()).await.unwrap();
    // Pongs acknowledge all preceding messages on each stream.
    for client in [&mut helper, &mut phone] {
        client.send(Packet::Ping(Default::default())).await.unwrap();
        assert!(matches!(receive(client).await, Packet::Pong(_)));
    }
    approve(&mut helper, &mut phone, true, true).await;
    phone.send(frame.clone()).await.unwrap();
    assert_eq!(receive(&mut helper).await, frame);

    for blocked in [
        json!({"type":"tap","x":-0.1,"y":0.5}),
        json!({"type":"swipe","x":0,"y":0,"toX":2,"toY":1,"duration":500}),
        json!({"type":"swipe","x":0,"y":0,"toX":1,"toY":1,"duration":1501}),
    ] {
        send_json(&mut helper, blocked).await;
    }
    for allowed in [
        json!({"type":"tap","x":0.0,"y":0.5}),
        json!({"type":"point","x":1,"y":1}),
        json!({"type":"swipe","x":0,"y":1,"toX":1,"toY":0,"duration":100}),
        json!({"type":"back"}),
        json!({"type":"home"}),
    ] {
        send_json(&mut helper, allowed.clone()).await;
        assert_eq!(receive_json(&mut phone).await, allowed);
    }
    send_json(&mut phone, json!({"type":"stop"})).await;
    assert_eq!(receive_json(&mut helper).await["type"], "ended");
    assert_eq!(receive_json(&mut phone).await["type"], "ended");
}

#[tokio::test]
async fn point_only_and_read_only_cannot_escalate() {
    for point in [true, false] {
        let (mut helper, mut phone) = pair(&server().await).await;
        approve(&mut helper, &mut phone, false, point).await;
        send_json(&mut helper, json!({"type":"tap","x":1,"y":1})).await;
        send_json(&mut helper, json!({"type":"back"})).await;
        let marker = json!({"type":"point","x":0.5,"y":0.5});
        send_json(&mut helper, marker.clone()).await;
        if point {
            assert_eq!(receive_json(&mut phone).await, marker);
        }
        helper.send(Packet::Ping(Default::default())).await.unwrap();
        assert!(matches!(receive(&mut helper).await, Packet::Pong(_)));
        send_json(
            &mut phone,
            json!({"type":"ready","control":true,"point":true}),
        )
        .await;
        assert_eq!(receive_json(&mut helper).await["type"], "error");
        assert_eq!(receive_json(&mut phone).await["type"], "error");
    }
}

#[tokio::test]
async fn disconnect_and_unrecognized_input_end_both_sides() {
    let url = server().await;
    let (helper, mut phone) = pair(&url).await;
    drop(helper);
    assert_eq!(receive_json(&mut phone).await["type"], "ended");

    let (mut helper, mut phone) = pair(&url).await;
    approve(&mut helper, &mut phone, true, true).await;
    send_json(&mut helper, json!({"type":"home","extra":true})).await;
    assert_eq!(receive_json(&mut phone).await["type"], "error");
    assert_eq!(receive_json(&mut helper).await["type"], "error");

    let (mut helper, mut phone) = pair(&url).await;
    approve(&mut helper, &mut phone, false, false).await;
    // The relay may close the socket as soon as it reads the frame header.
    let _ = phone.send(Packet::binary(vec![0u8; MAX_JPEG + 1])).await;
    assert_eq!(receive_json(&mut helper).await["type"], "ended");
}

#[test]
fn expired_codes_and_guess_budget() {
    let relay = Relay::new(KEY);
    let (code, _receiver) = relay.invite();
    relay
        .registry
        .lock()
        .unwrap()
        .waiting
        .get_mut(&code)
        .unwrap()
        .created -= INVITE_LIFETIME;
    for _ in 0..60 {
        assert_eq!(
            relay.authenticate(Hello::Join { code: code.clone() }).err(),
            Some("协助码无效、已使用或已过期")
        );
    }
    let create = || Hello::Create {
        key: KEY.into(),
        name: "小林".into(),
    };
    assert_eq!(
        relay.authenticate(create()).err(),
        Some("尝试次数过多，请稍后再试")
    );
    for failure in &mut relay.registry.lock().unwrap().failures {
        *failure -= Duration::from_secs(60);
    }
    assert!(relay.authenticate(create()).is_ok());
}

#[tokio::test]
async fn floods_are_closed_even_before_consent() {
    let (mut helper, mut phone) = pair(&server().await).await;
    for _ in 0..21 {
        send_json(&mut helper, json!({"type":"home"})).await;
    }
    assert_eq!(receive_json(&mut phone).await["type"], "error");
    assert_eq!(receive_json(&mut helper).await["type"], "error");
}
