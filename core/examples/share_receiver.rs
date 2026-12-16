//! A receiver with a real device, for the Share extension check
//! (app/tool/test-incoming-media-share-ios.sh): it opens what the extension
//! sends to an encrypted chat, as another person's client would.
//!
//!   share_receiver prepare HS AS_TOKEN DIR LOCALPART
//!       signs LOCALPART in through the demo backend's appservice, uploads
//!       the device's keys and prints the user ID
//!   share_receiver say     HS DIR ROOM_ID TEXT
//!       joins ROOM_ID and sends TEXT (encrypted, in an encrypted chat)
//!   share_receiver verify  HS DIR ROOM_ID SINCE_MS MEDIA_DIR
//!       joins ROOM_ID, syncs, and prints one JSON line per media message
//!       sent there since SINCE_MS: its type, whether it was encrypted and
//!       decrypted, and where its downloaded (decrypted) media was saved in
//!       MEDIA_DIR, for app/tool/share-fixtures/open_media.swift to decode
//!
//! The device's store and session live in DIR.

use std::{path::Path, time::Duration};

use anyhow::{bail, Context, Result};
use matrix_sdk::{
    authentication::matrix::MatrixSession,
    config::SyncSettings,
    media::{MediaFormat, MediaRequestParameters},
    room::MessagesOptions,
    ruma::{
        events::{
            room::message::{MessageType, RoomMessageEventContent},
            AnySyncMessageLikeEvent, AnySyncTimelineEvent, SyncMessageLikeEvent,
        },
        OwnedRoomId, UInt,
    },
    store::RoomLoadSettings,
    Client, RoomState,
};

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["prepare", hs, as_token, dir, localpart] => prepare(hs, as_token, Path::new(dir), localpart).await,
        ["say", hs, dir, room, text] => say(hs, Path::new(dir), room.parse()?, text).await,
        ["verify", hs, dir, room, since, media] => {
            verify(hs, Path::new(dir), room.parse()?, since.parse()?, Path::new(media)).await
        }
        _ => bail!(
            "usage: share_receiver prepare HS AS_TOKEN DIR LOCALPART | say HS DIR ROOM_ID TEXT | verify HS DIR ROOM_ID SINCE_MS MEDIA_DIR"
        ),
    }
}

async fn client(hs: &str, dir: &Path) -> Result<Client> {
    Ok(Client::builder().homeserver_url(hs).sqlite_store(dir.join("store"), None).build().await?)
}

async fn prepare(hs: &str, as_token: &str, dir: &Path, localpart: &str) -> Result<()> {
    std::fs::create_dir_all(dir)?;
    // Every prepare logs in a new device, whose keys can't go in a store an
    // earlier run's device made.
    let store = dir.join("store");
    if store.exists() {
        std::fs::remove_dir_all(&store)?;
    }
    let http = matrix_sdk::reqwest::Client::new();
    let _ = http
        .post(format!("{hs}/_matrix/client/v3/register"))
        .bearer_auth(as_token)
        .header("Content-Type", "application/json")
        .body(serde_json::json!({"type": "m.login.application_service", "username": localpart}).to_string())
        .send()
        .await?;
    let response = http
        .post(format!("{hs}/_matrix/client/v3/login"))
        .bearer_auth(as_token)
        .header("Content-Type", "application/json")
        .body(serde_json::json!({
            "type": "m.login.application_service",
            "identifier": {"type": "m.id.user", "user": localpart},
            "initial_device_display_name": "Share check receiver",
        }).to_string())
        .send()
        .await?
        .error_for_status()?;
    let login: serde_json::Value = serde_json::from_slice(&response.bytes().await?)?;
    // MatrixSession's own (flat) form.
    let session = serde_json::json!({
        "user_id": login["user_id"], "device_id": login["device_id"], "access_token": login["access_token"],
    });
    std::fs::write(dir.join("session.json"), session.to_string())?;
    let client = restore(hs, dir).await?;
    // Uploads the device's keys, so senders encrypt for it.
    client.sync_once(SyncSettings::new().timeout(Duration::ZERO)).await?;
    println!("{}", login["user_id"].as_str().unwrap_or_default());
    Ok(())
}

async fn restore(hs: &str, dir: &Path) -> Result<Client> {
    let session: MatrixSession = serde_json::from_slice(&std::fs::read(dir.join("session.json"))?)?;
    let client = client(hs, dir).await?;
    client.matrix_auth().restore_session(session, RoomLoadSettings::default()).await?;
    Ok(client)
}

async fn joined(hs: &str, dir: &Path, room_id: &OwnedRoomId) -> Result<Client> {
    let client = restore(hs, dir).await?;
    client.sync_once(SyncSettings::new().timeout(Duration::ZERO)).await?;
    if client.get_room(room_id).map(|r| r.state()) != Some(RoomState::Joined) {
        client.join_room_by_id(room_id).await?;
        client.sync_once(SyncSettings::new().timeout(Duration::ZERO)).await?;
    }
    Ok(client)
}

async fn say(hs: &str, dir: &Path, room_id: OwnedRoomId, text: &str) -> Result<()> {
    let client = joined(hs, dir, &room_id).await?;
    let room = client.get_room(&room_id).context("not in the room")?;
    room.send(RoomMessageEventContent::text_plain(text)).await?;
    Ok(())
}

async fn verify(hs: &str, dir: &Path, room_id: OwnedRoomId, since: u64, media_dir: &Path) -> Result<()> {
    std::fs::create_dir_all(media_dir)?;
    let client = joined(hs, dir, &room_id).await?;
    // Room keys arrive as to-device messages; give them a few syncs.
    for _ in 0..3 {
        client.sync_once(SyncSettings::new().timeout(Duration::from_secs(2))).await?;
    }
    let room = client.get_room(&room_id).context("not in the room")?;
    let messages = room.messages(MessagesOptions::backward()).await?;
    let mut chunk = messages.chunk;
    chunk.reverse();
    for (index, event) in chunk.into_iter().enumerate() {
        let encrypted = event.encryption_info().is_some();
        let Ok(AnySyncTimelineEvent::MessageLike(AnySyncMessageLikeEvent::RoomMessage(SyncMessageLikeEvent::Original(
            message,
        )))) = event.raw().deserialize()
        else {
            continue;
        };
        if u64::from(message.origin_server_ts.0) < since {
            continue;
        }
        println!("{}", describe(&client, message.content, encrypted, &media_dir.join(index.to_string())).await);
    }
    Ok(())
}

/// Downloads (and decrypts) the message's media into `save_as` plus its
/// body's extension; decoding it is open_media.swift's job.
async fn describe(client: &Client, content: RoomMessageEventContent, encrypted: bool, save_as: &Path) -> serde_json::Value {
    let (msgtype, source, size) = match &content.msgtype {
        MessageType::Image(c) => ("m.image", c.source.clone(), c.info.as_ref().and_then(|i| i.size)),
        MessageType::Video(c) => ("m.video", c.source.clone(), c.info.as_ref().and_then(|i| i.size)),
        other => return serde_json::json!({"msgtype": other.msgtype(), "encrypted": encrypted}),
    };
    let request = MediaRequestParameters { source, format: MediaFormat::File };
    let media = match client.media().get_media_content(&request, false).await {
        Ok(bytes) => {
            let ext = Path::new(content.body()).extension().and_then(|e| e.to_str()).unwrap_or("bin");
            let path = save_as.with_extension(ext);
            match std::fs::write(&path, &bytes) {
                Ok(()) => serde_json::json!({
                    "bytes": bytes.len(),
                    "size_matches": size == UInt::new(bytes.len() as u64),
                    "path": path,
                }),
                Err(e) => serde_json::json!({"error": e.to_string()}),
            }
        }
        Err(e) => serde_json::json!({"error": e.to_string()}),
    };
    serde_json::json!({"msgtype": msgtype, "encrypted": encrypted, "body": content.body(), "media": media})
}
