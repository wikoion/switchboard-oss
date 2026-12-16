//! The iOS Share extension's way into the core: three C functions that take
//! and return JSON. The extension can't run Flutter, so it links the core's
//! framework and calls these directly, on a background queue (they block).
//!
//! Each call restores the app's Matrix device from the session and store
//! passphrase the app published, in a short-lived client of its own:
//! - the crypto store is the app's, in the App Group, guarded by the SDK's
//!   cross-process lock under a holder name of its own (the app's is
//!   "main"), so the two processes never write it at the same time;
//! - room state is kept in memory, filled by one filtered `/sync` that
//!   fetches each room's state but no history, so the app's own room cache
//!   is never written from here. The chooser names chats as the app does,
//!   from the app's cached room summaries, which it only reads; the fresh
//!   state decides which chats can take the selection.
//!
//! A chat is offered only when everything about it could be checked: its
//! membership, encryption, power levels for the event type it sends, and
//! its bridge's `com.beeper.room_features`, every limit of which is checked
//! against every selected file (type, size, dimensions and length; a limit
//! it doesn't know counts as one it can't check). If any of those can't be
//! read, the chat says why instead.
//!
//! Sends go one item at a time, each with the transaction ID the extension
//! gave it and waiting for the server's acknowledgement, so retrying a
//! partly failed share can't post an item twice.

use std::{
    collections::HashMap,
    ffi::{c_char, CStr, CString},
    path::{Path, PathBuf},
    time::Duration,
};

use anyhow::{anyhow, bail, Context, Result};
use matrix_sdk::{
    attachment::AttachmentConfig,
    authentication::matrix::MatrixSession,
    config::{StoreConfig, SyncSettings},
    cross_process_lock::CrossProcessLockConfig,
    deserialized_responses::RawAnySyncOrStrippedState,
    ruma::{
        api::client::{
            filter::{FilterDefinition, LazyLoadOptions},
            sync::sync_events::v3::Filter,
        },
        events::{MessageLikeEventType, StateEventType},
        OwnedRoomId, OwnedTransactionId, UserId,
    },
    store::RoomLoadSettings,
    Client, Room, RoomDisplayName, RoomState, SqliteCryptoStore, SqliteStateStore,
};
use matrix_sdk_base::store::StateStore;
use serde::{Deserialize, Serialize};

use crate::{
    api::client::attachment_info,
    convert::{self, FileFeatures},
    runtime,
};

/// The holder name the extension takes the store lock under. Distinct from
/// the SDK's default, "main", which the app uses.
pub const LOCK_HOLDER: &str = "share-extension";

/// The largest item the extension sends. The whole file is read into
/// memory, and extensions are killed well before the app would be; larger
/// media has to be sent from the app.
pub const MAX_ITEM_BYTES: u64 = 40 * 1024 * 1024;

/// What the app published for the extension, and where its store is.
#[derive(Deserialize)]
struct Credentials {
    /// The JSON the app restores its session from: the homeserver URL and
    /// the Matrix session.
    session_json: String,
    passphrase: String,
    /// The Matrix store directory in the App Group.
    store_dir: String,
}

#[derive(Deserialize)]
struct StoredSession {
    homeserver_url: String,
    session: MatrixSession,
}

/// The kinds of media in a selection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Image,
    Video,
}

impl Kind {
    fn msgtype(self) -> &'static str {
        match self {
            Kind::Image => "m.image",
            Kind::Video => "m.video",
        }
    }

    fn noun(self, plural: bool) -> &'static str {
        match (self, plural) {
            (Kind::Image, false) => "photo",
            (Kind::Image, true) => "photos",
            (Kind::Video, false) => "video",
            (Kind::Video, true) => "videos",
        }
    }
}

/// One staged file as the checks see it: what the event will say about it.
/// Its type is the one the attachment goes out with, its size is the file
/// on disk, and its dimensions and duration are what staging measured
/// (none when it couldn't).
#[derive(Clone, Debug)]
pub struct Selected {
    /// How the person sees it: "Photo 2".
    pub label: String,
    pub kind: Kind,
    pub mime_type: String,
    pub size: u64,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub duration_ms: Option<u32>,
}

impl Selected {
    async fn of(item: &ShareItem) -> Result<Selected> {
        let kind = kind_of(&item.mime_type).ok_or_else(|| anyhow!("Only photos and videos can be shared"))?;
        let mime = sent_mime(item)?;
        let size = tokio::fs::metadata(&item.path)
            .await
            .with_context(|| format!("{} is gone from the share", item.label()))?
            .len();
        if size > MAX_ITEM_BYTES {
            bail!("{} is too large to send from the share sheet; send it from Switchboard", item.label());
        }
        Ok(Selected {
            label: item.label(),
            kind,
            mime_type: mime.to_string(),
            size,
            width: item.width,
            height: item.height,
            duration_ms: item.duration_ms,
        })
    }

    async fn all(items: &[ShareItem]) -> Result<Vec<Selected>> {
        if items.is_empty() {
            bail!("Nothing to share");
        }
        let mut selected = Vec::with_capacity(items.len());
        for item in items {
            selected.push(Selected::of(item).await?);
        }
        Ok(selected)
    }
}

/// The chooser's request: the same staged items a send takes, so both
/// check the files themselves.
#[derive(Deserialize)]
struct ChatsRequest {
    #[serde(flatten)]
    credentials: Credentials,
    items: Vec<ShareItem>,
}

/// One chat for the chooser. Chats that can't take the selection are
/// listed too, greyed out with the reason.
#[derive(Serialize, Debug, PartialEq)]
pub struct ShareChat {
    pub room_id: String,
    pub name: String,
    pub encrypted: bool,
    /// Why this chat can't take the selection; none when it can.
    pub unavailable: Option<String>,
}

#[derive(Deserialize)]
struct SendRequest {
    #[serde(flatten)]
    credentials: Credentials,
    room_id: String,
    items: Vec<ShareItem>,
}

/// One staged media file.
#[derive(Deserialize, Clone)]
struct ShareItem {
    /// The extension's copy of the file.
    path: String,
    mime_type: String,
    /// The name the receiver sees.
    file_name: String,
    width: Option<u32>,
    height: Option<u32>,
    duration_ms: Option<u32>,
    /// Kept by the extension for this item, and reused when it retries.
    transaction_id: String,
    /// How the person sees it: "Photo 2".
    #[serde(default)]
    label: Option<String>,
}

impl ShareItem {
    fn label(&self) -> String {
        self.label.clone().unwrap_or_else(|| self.file_name.clone())
    }
}

/// What happened to one item.
#[derive(Serialize, Debug)]
struct ItemResult {
    transaction_id: String,
    /// The event the server acknowledged.
    event_id: Option<String>,
    error: Option<String>,
}

/// The type an item's attachment goes out with, as the SDK writes it into
/// the event's `info.mimetype`: what the bridge checks.
fn sent_mime(item: &ShareItem) -> Result<mime::Mime> {
    item.mime_type.parse().with_context(|| format!("{} has an unknown media type", item.label()))
}

/// Why a chat bridged with `features` for this item's message type can't
/// take `item`, or none when it can.
///
/// Every field of the decoded record is named here, so a field added to
/// `FileFeatures` doesn't compile until this decides what it means for a
/// send. Each limit the item can't be measured against refuses it, and so
/// does any field the decoder didn't know.
fn refusal(features: &FileFeatures, item: &Selected) -> Option<String> {
    let FileFeatures {
        mime_types: _, // read through mime_level
        // The extension sends no caption: the body is the file name, which
        // mautrix doesn't count as one.
        caption: _,
        max_caption_length: _,
        max_size,
        max_width,
        max_height,
        max_duration,
        // The extension sends nothing view-once, which every network takes.
        view_limited_types: _,
        unknown,
    } = features;
    let nouns = item.kind.noun(true);
    if !unknown.is_empty() {
        let names: Vec<&str> = unknown.keys().map(String::as_str).collect();
        tracing::warn!("share: unknown file limits for {nouns}: {}", names.join(", "));
        return Some(format!("This chat has limits on {nouns} that can't be checked here"));
    }
    // Levels 0 and below lose the file or turn it into something else, so
    // only partial (1) and full (2) support count as taking it; mautrix
    // itself refuses only -2.
    if features.mime_level(&item.mime_type) <= 0 {
        let essence = item.mime_type.split(';').next().unwrap_or(&item.mime_type);
        let format = essence.split('/').nth(1).unwrap_or(essence).to_uppercase();
        return Some(format!("This chat doesn't take {format} {nouns}"));
    }
    // Zero means no limit for these, as mautrix omits them when zero.
    if let Some(max) = max_size.filter(|m| *m != 0)
        && i64::try_from(item.size).map_or(true, |size| size > max)
    {
        return Some(format!("{} is larger than this chat takes ({})", item.label, megabytes(max)));
    }
    for (max, measured, what) in [(max_width, item.width, "wider"), (max_height, item.height, "taller")] {
        let Some(max) = max.filter(|m| *m != 0) else { continue };
        match measured {
            None => return Some(format!("{}'s size couldn't be measured to check this chat's limit", item.label)),
            Some(px) if i64::from(px) > max => {
                return Some(format!("{} is {what} than this chat takes ({max} pixels)", item.label))
            }
            Some(_) => {}
        }
    }
    // mautrix compares the event's duration, 0 when it has none, which a
    // photo never does; a video's has to be known.
    if let Some(max) = *max_duration {
        let duration_ms = match (item.kind, item.duration_ms) {
            (_, Some(ms)) => i64::from(ms),
            (Kind::Image, None) => 0,
            (Kind::Video, None) => {
                return Some(format!("{}'s length couldn't be measured to check this chat's limit", item.label))
            }
        };
        if duration_ms > max.saturating_mul(1000) {
            return Some(format!("{} is longer than this chat takes ({})", item.label, seconds(max)));
        }
    }
    None
}

fn seconds(s: i64) -> String {
    if s >= 60 && s % 60 == 0 { format!("{} min", s / 60) } else { format!("{s} s") }
}

/// Why a chat can't take a selection, or none when it can.
///
/// `files` is the `file` part of the room's `com.beeper.room_features`,
/// none for a room that isn't bridged (where any media goes). Every item is
/// checked against its message type's whole entry (see `refusal`).
pub(crate) fn unavailable_reason(
    state: RoomState,
    can_send: bool,
    files: Option<&HashMap<String, FileFeatures>>,
    selection: &[Selected],
) -> Option<String> {
    match state {
        RoomState::Joined => {}
        RoomState::Invited => return Some("Invitation not accepted yet".to_owned()),
        _ => return Some("You're not in this chat".to_owned()),
    }
    if !can_send {
        return Some("You can't send messages here".to_owned());
    }
    let files = files?;
    let refused: Vec<Kind> = [Kind::Image, Kind::Video]
        .into_iter()
        .filter(|k| selection.iter().any(|s| s.kind == *k) && !files.contains_key(k.msgtype()))
        .collect();
    match refused.as_slice() {
        [] => {}
        [k] => return Some(format!("This chat doesn't take {}", k.noun(true))),
        _ => return Some("This chat doesn't take photos or videos".to_owned()),
    }
    selection.iter().find_map(|item| refusal(&files[item.kind.msgtype()], item))
}

fn megabytes(bytes: i64) -> String {
    let mb = bytes as f64 / (1024.0 * 1024.0);
    if mb >= 10.0 { format!("{mb:.0} MB") } else { format!("{mb:.1} MB") }
}

/// The event type a message to `room` goes out as: `m.room.encrypted` in an
/// encrypted room, which is what its power levels have to allow.
fn sent_event_type(encrypted: bool) -> MessageLikeEventType {
    if encrypted { MessageLikeEventType::RoomEncrypted } else { MessageLikeEventType::RoomMessage }
}

/// The `file` part of the room's `com.beeper.room_features`: none when the
/// room has no such record (it isn't bridged), an error when the record
/// can't be read, so a failed lookup is never taken for no restrictions.
async fn room_file_features(room: &Room) -> Result<Option<HashMap<String, FileFeatures>>> {
    let events = room.get_state_events(StateEventType::from("com.beeper.room_features")).await?;
    let Some(raw) = events.first() else { return Ok(None) };
    let json = match raw {
        RawAnySyncOrStrippedState::Sync(r) => r.json().get().to_owned(),
        RawAnySyncOrStrippedState::Stripped(r) => r.json().get().to_owned(),
    };
    convert::room_file_features(&json).map(Some).ok_or_else(|| anyhow!("unreadable com.beeper.room_features"))
}

/// Whether `room` can take `selection` from `user`, after the refresh:
/// whether it's encrypted, and why it can't take it, if it can't. Anything
/// that can't be checked makes the chat unavailable, saying so.
async fn check(room: &Room, user: &UserId, selection: &[Selected]) -> (bool, Option<String>) {
    let encrypted = match room.latest_encryption_state().await {
        Ok(state) => state.is_encrypted(),
        Err(_) => return (false, Some("Couldn't check this chat's encryption".to_owned())),
    };
    let state = room.state();
    let can_send = match state {
        RoomState::Joined => match room.power_levels().await {
            Ok(levels) => levels.user_can_send_message(user, sent_event_type(encrypted)),
            Err(e) => {
                tracing::warn!("share: power levels of {} unknown: {e}", room.room_id());
                return (encrypted, Some("Couldn't check your permissions here".to_owned()));
            }
        },
        _ => false,
    };
    let files = match room_file_features(room).await {
        Ok(files) => files,
        Err(e) => {
            tracing::warn!("share: features of {} unknown: {e:#}", room.room_id());
            return (encrypted, Some("Couldn't check what this chat can take".to_owned()));
        }
    };
    (encrypted, unavailable_reason(state, can_send, files.as_ref(), selection))
}

/// A client on the app's device: the shared crypto store, room state in
/// memory, and the store lock held for as long as the guard lives.
struct Session {
    client: Client,
    _lock: Option<matrix_sdk::cross_process_lock::CrossProcessLockGuard>,
}

async fn open(credentials: &Credentials) -> Result<Session> {
    let dir = Path::new(&credentials.store_dir);
    // Never create a store here: a missing one means the app hasn't set the
    // extension up, and a new one would be a different device's keys.
    if !dir.join("matrix-sdk-crypto.sqlite3").exists() {
        bail!("Open Switchboard once to set up sharing");
    }
    let stored: StoredSession =
        serde_json::from_str(&credentials.session_json).context("the shared session can't be read")?;
    let crypto = SqliteCryptoStore::open(dir, Some(&credentials.passphrase))
        .await
        .context("the shared store can't be opened")?;
    let lock = CrossProcessLockConfig::MultiProcess { holder_name: LOCK_HOLDER.to_owned() };
    let client = Client::builder()
        .homeserver_url(&stored.homeserver_url)
        .store_config(StoreConfig::new(lock.clone()).crypto_store(crypto))
        .cross_process_store_config(lock)
        .build()
        .await?;
    client.matrix_auth().restore_session(stored.session, RoomLoadSettings::default()).await?;
    client.encryption().enable_cross_process_store_lock(LOCK_HOLDER.to_owned()).await?;
    // Waits while the app is syncing; it lets go when it goes to the
    // background, which it has whenever the share sheet is up.
    let guard = client.encryption().spin_lock_store(Some(10_000)).await?;
    Ok(Session { client, _lock: guard })
}

/// Fetches the state of every room, without history and with only the
/// members the summary needs.
async fn refresh(client: &Client) -> Result<()> {
    let mut filter = FilterDefinition::default();
    filter.room.timeline.limit = Some(1u32.into());
    filter.room.state.lazy_load_options = LazyLoadOptions::Enabled { include_redundant_members: false };
    filter.room.timeline.lazy_load_options = filter.room.state.lazy_load_options.clone();
    // Presence and account data aren't needed here.
    filter.presence.not_types = vec!["*".to_owned()];
    filter.account_data.not_types = vec!["*".to_owned()];
    let settings = SyncSettings::new()
        .filter(Filter::FilterDefinition(filter))
        .full_state(true)
        .timeout(Duration::ZERO);
    client.sync_once(settings).await.context("Couldn't reach the server to check your chats")?;
    Ok(())
}

/// The names the app shows its chats under, from the room summaries it
/// cached in its state store (`RoomInfo`'s cached display name), by room
/// ID. Read only; empty when the store can't be read, and the chooser then
/// names chats from the fresh state.
async fn cached_names(store_dir: &Path, passphrase: &str) -> HashMap<String, String> {
    let read = async {
        if !store_dir.join(matrix_sdk::STATE_STORE_DATABASE_NAME).exists() {
            bail!("no state store");
        }
        let store = SqliteStateStore::open(store_dir, Some(passphrase)).await?;
        let infos = store.get_room_infos(&RoomLoadSettings::All).await?;
        Ok::<_, anyhow::Error>(
            infos
                .into_iter()
                .filter_map(|info| {
                    let value = serde_json::to_value(&info).ok()?;
                    let name: RoomDisplayName = serde_json::from_value(value.get("cached_display_name")?.clone()).ok()?;
                    (name != RoomDisplayName::Empty).then(|| (info.room_id().to_string(), name.to_string()))
                })
                .collect(),
        )
    };
    read.await.unwrap_or_else(|e| {
        tracing::warn!("share: the app's room summaries can't be read: {e:#}");
        HashMap::new()
    })
}

async fn chats(request: ChatsRequest) -> Result<Vec<ShareChat>> {
    let session = open(&request.credentials).await?;
    let selection = Selected::all(&request.items).await?;
    let names = cached_names(Path::new(&request.credentials.store_dir), &request.credentials.passphrase).await;
    let client = &session.client;
    refresh(client).await?;
    let user = client.user_id().ok_or_else(|| anyhow!("not signed in"))?.to_owned();
    let mut chats = Vec::new();
    for room in client.joined_rooms().into_iter().chain(client.invited_rooms()) {
        // Spaces hold chats; they don't take messages.
        if room.is_space() {
            continue;
        }
        let name = match names.get(room.room_id().as_str()) {
            Some(name) => name.clone(),
            None => room.display_name().await.map(|n| n.to_string()).unwrap_or_else(|_| room.room_id().to_string()),
        };
        let (encrypted, unavailable) = check(&room, &user, &selection).await;
        chats.push(ShareChat { room_id: room.room_id().to_string(), name, encrypted, unavailable });
    }
    chats.sort_by(|a, b| {
        (a.unavailable.is_some(), a.name.to_lowercase()).cmp(&(b.unavailable.is_some(), b.name.to_lowercase()))
    });
    Ok(chats)
}

fn kind_of(mime: &str) -> Option<Kind> {
    match mime.split('/').next() {
        Some("image") => Some(Kind::Image),
        Some("video") => Some(Kind::Video),
        _ => None,
    }
}

async fn send_item(room: &Room, item: &ShareItem) -> Result<String> {
    let mime = sent_mime(item)?;
    let size = Selected::of(item).await?.size;
    let data = tokio::fs::read(&item.path).await.context("the staged file can't be read")?;
    let info = attachment_info(&mime, size, item.width, item.height, item.duration_ms, false);
    let config = AttachmentConfig {
        txn_id: Some(OwnedTransactionId::from(item.transaction_id.as_str())),
        info: Some(info),
        ..Default::default()
    };
    let response = room.send_attachment(item.file_name.clone(), &mime, data, config).await?;
    Ok(response.event_id.to_string())
}

async fn send(request: SendRequest) -> Result<Vec<ItemResult>> {
    let session = open(&request.credentials).await?;
    let selection = Selected::all(&request.items).await?;
    let client = &session.client;
    let room_id: OwnedRoomId = request.room_id.parse()?;
    // Permissions and features may have changed since the chat was chosen:
    // the same refresh and the same checks as the chooser's, on the same
    // files. (A /sync filtered to this one room left its power levels out
    // of the store on the Simulator.) The homeserver enforces power levels
    // again when each event arrives.
    refresh(client).await?;
    let room = client.get_room(&room_id).ok_or_else(|| anyhow!("You're not in this chat any more"))?;
    let user = client.user_id().ok_or_else(|| anyhow!("not signed in"))?.to_owned();
    if let (_, Some(reason)) = check(&room, &user, &selection).await {
        bail!(reason);
    }
    let mut results = Vec::new();
    for item in &request.items {
        let result = send_item(&room, item).await;
        results.push(ItemResult {
            transaction_id: item.transaction_id.clone(),
            event_id: result.as_ref().ok().cloned(),
            error: result.err().map(|e| format!("{e:#}")),
        });
    }
    Ok(results)
}

/// Runs `call` on the JSON at `request` and returns the JSON answer:
/// `{"ok": ...}` or `{"error": "..."}`. Never null.
fn respond<Req, Resp, F, Fut>(request: *const c_char, call: F) -> *mut c_char
where
    Req: for<'de> Deserialize<'de> + Send + 'static,
    Resp: Serialize + Send + 'static,
    F: FnOnce(Req) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = Result<Resp>> + Send + 'static,
{
    let answer = (|| -> Result<Resp> {
        if request.is_null() {
            bail!("no request");
        }
        // SAFETY: the caller passes a NUL-terminated string that outlives
        // this call.
        let text = unsafe { CStr::from_ptr(request) }.to_str()?;
        let req: Req = serde_json::from_str(text).context("bad request")?;
        runtime::block_on(call(req))
    })();
    let json = match answer {
        Ok(v) => serde_json::json!({ "ok": v }),
        Err(e) => serde_json::json!({ "error": format!("{e:#}") }),
    };
    CString::new(json.to_string()).unwrap_or_default().into_raw()
}

/// The chats a selection can go to. `request`: the credentials and the
/// staged `items`, as for [`sb_share_send`]. Free the answer with
/// [`sb_share_free`].
#[unsafe(no_mangle)]
pub extern "C" fn sb_share_chats(request: *const c_char) -> *mut c_char {
    respond(request, chats)
}

/// Sends staged items to a chat, in order. `request`: the credentials,
/// `room_id` and `items`. The answer lists each item's event ID or error.
/// Free it with [`sb_share_free`].
#[unsafe(no_mangle)]
pub extern "C" fn sb_share_send(request: *const c_char) -> *mut c_char {
    respond(request, send)
}

/// Frees an answer from this module.
#[unsafe(no_mangle)]
pub extern "C" fn sb_share_free(answer: *mut c_char) {
    if !answer.is_null() {
        // SAFETY: made by `CString::into_raw` in `respond`.
        drop(unsafe { CString::from_raw(answer) });
    }
}

/// Where the store moved to, for a path the app hands the core.
pub fn store_dir_override() -> Option<PathBuf> {
    std::env::var_os("SB_MATRIX_STORE_DIR").filter(|v| !v.is_empty()).map(PathBuf::from)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(label: &str, kind: Kind, mime: &str, size: u64) -> Selected {
        let (width, height, duration_ms) = match kind {
            Kind::Image => (Some(1200), Some(900), None),
            Kind::Video => (Some(640), Some(360), Some(1_500)),
        };
        Selected { label: label.to_owned(), kind, mime_type: mime.to_owned(), size, width, height, duration_ms }
    }

    fn photo() -> Selected {
        item("Photo 1", Kind::Image, "image/jpeg", 2_000)
    }

    fn video() -> Selected {
        item("Video 1", Kind::Video, "video/mp4", 50_000)
    }

    fn files(json: &str) -> HashMap<String, FileFeatures> {
        convert::room_file_features(json).unwrap()
    }

    fn reason(files: &HashMap<String, FileFeatures>, selection: &[Selected]) -> Option<String> {
        unavailable_reason(RoomState::Joined, true, Some(files), selection)
    }

    #[test]
    fn joined_chat_with_permission_takes_anything_when_not_bridged() {
        assert_eq!(unavailable_reason(RoomState::Joined, true, None, &[photo(), video()]), None);
    }

    #[test]
    fn invited_and_left_chats_are_unavailable() {
        assert_eq!(
            unavailable_reason(RoomState::Invited, true, None, &[photo()]).as_deref(),
            Some("Invitation not accepted yet")
        );
        assert!(unavailable_reason(RoomState::Left, true, None, &[photo()]).is_some());
    }

    #[test]
    fn read_only_chat_is_unavailable() {
        assert_eq!(
            unavailable_reason(RoomState::Joined, false, None, &[photo()]).as_deref(),
            Some("You can't send messages here")
        );
    }

    #[test]
    fn features_are_checked_for_the_whole_selection() {
        let photos_only = files(r#"{"file":{"m.image":{"mime_types":{"image/*":2}}}}"#);
        assert_eq!(reason(&photos_only, &[photo()]), None);
        assert_eq!(reason(&photos_only, &[photo(), video()]).as_deref(), Some("This chat doesn't take videos"));
        let neither = files(r#"{"file":{"m.file":{"mime_types":{"*/*":2}}}}"#);
        assert_eq!(reason(&neither, &[video(), photo()]).as_deref(), Some("This chat doesn't take photos or videos"));
        let videos_only = files(r#"{"file":{"m.video":{"mime_types":{"video/*":2}}}}"#);
        assert_eq!(reason(&videos_only, &[photo()]).as_deref(), Some("This chat doesn't take photos"));
    }

    #[test]
    fn each_file_type_is_checked_against_the_chat() {
        let jpeg_only = files(r#"{"file":{"m.image":{"mime_types":{"image/jpeg":2}},"m.video":{"mime_types":{"video/*":1}}}}"#);
        let png = item("Photo 2", Kind::Image, "image/png", 2_000);
        assert_eq!(reason(&jpeg_only, &[photo(), video()]), None);
        assert_eq!(reason(&jpeg_only, &[photo(), png]).as_deref(), Some("This chat doesn't take PNG photos"));
        let rejected = files(r#"{"file":{"m.video":{"mime_types":{"video/mp4":2,"video/quicktime":-2}}}}"#);
        let mov = item("Video 2", Kind::Video, "video/quicktime", 10);
        assert_eq!(reason(&rejected, &[mov]).as_deref(), Some("This chat doesn't take QUICKTIME videos"));
        // An entry with no type list takes no type, as in mautrix.
        let no_list = files(r#"{"file":{"m.image":{"max_size":5000}}}"#);
        assert_eq!(reason(&no_list, &[photo()]).as_deref(), Some("This chat doesn't take JPEG photos"));
        // Unsupported with a fallback, or dropped, isn't taking it as sent.
        for level in [0, -1] {
            let lossy = files(&format!(r#"{{"file":{{"m.image":{{"mime_types":{{"image/*":{level}}}}}}}}}"#));
            assert!(reason(&lossy, &[photo()]).is_some(), "level {level}");
        }
    }

    #[test]
    fn each_file_size_is_checked_against_the_chat() {
        let small = files(
            r#"{"file":{"m.image":{"mime_types":{"*/*":2},"max_size":2000},"m.video":{"mime_types":{"*/*":2},"max_size":16777216}}}"#,
        );
        assert_eq!(reason(&small, &[photo(), video()]), None);
        let big = item("Photo 3", Kind::Image, "image/jpeg", 2_001);
        assert_eq!(
            reason(&small, &[photo(), big]).as_deref(),
            Some("Photo 3 is larger than this chat takes (0.0 MB)")
        );
        let long = item("Video 2", Kind::Video, "video/mp4", 17_000_000);
        assert_eq!(reason(&small, &[long]).as_deref(), Some("Video 2 is larger than this chat takes (16 MB)"));
        // Zero is no limit: mautrix omits it.
        let zero = files(r#"{"file":{"m.image":{"mime_types":{"*/*":2},"max_size":0,"max_width":0}}}"#);
        assert_eq!(reason(&zero, &[photo()]), None);
    }

    #[test]
    fn each_file_dimension_is_checked_against_the_chat() {
        let hd = files(
            r#"{"file":{"m.image":{"mime_types":{"*/*":2},"max_width":1200,"max_height":900},"m.video":{"mime_types":{"*/*":2},"max_width":1280,"max_height":720}}}"#,
        );
        assert_eq!(reason(&hd, &[photo(), video()]), None);
        let wide = Selected { width: Some(1201), ..item("Photo 2", Kind::Image, "image/jpeg", 10) };
        assert_eq!(reason(&hd, &[wide]).as_deref(), Some("Photo 2 is wider than this chat takes (1200 pixels)"));
        let tall = Selected { height: Some(721), ..video() };
        assert_eq!(reason(&hd, &[tall]).as_deref(), Some("Video 1 is taller than this chat takes (720 pixels)"));
        let unmeasured = Selected { width: None, ..photo() };
        assert_eq!(
            reason(&hd, &[unmeasured]).as_deref(),
            Some("Photo 1's size couldn't be measured to check this chat's limit")
        );
    }

    #[test]
    fn each_video_length_is_checked_against_the_chat() {
        let short = files(
            r#"{"file":{"m.image":{"mime_types":{"*/*":2},"max_duration":1},"m.video":{"mime_types":{"*/*":2},"max_duration":1}}}"#,
        );
        // A photo has no length, which mautrix compares as 0.
        assert_eq!(reason(&short, &[photo()]), None);
        let one_second = Selected { duration_ms: Some(1_000), ..video() };
        assert_eq!(reason(&short, &[photo(), one_second]), None);
        assert_eq!(
            reason(&short, &[photo(), video()]).as_deref(),
            Some("Video 1 is longer than this chat takes (1 s)")
        );
        let unmeasured = Selected { duration_ms: None, ..video() };
        assert_eq!(
            reason(&short, &[unmeasured]).as_deref(),
            Some("Video 1's length couldn't be measured to check this chat's limit")
        );
        // Unlike the others, zero is a limit.
        let none = files(r#"{"file":{"m.video":{"mime_types":{"*/*":2},"max_duration":0}}}"#);
        assert!(reason(&none, &[video()]).is_some());
        let minutes = files(r#"{"file":{"m.video":{"mime_types":{"*/*":2},"max_duration":120}}}"#);
        let long = Selected { duration_ms: Some(120_001), ..video() };
        assert_eq!(reason(&minutes, &[long]).as_deref(), Some("Video 1 is longer than this chat takes (2 min)"));
    }

    #[test]
    fn limits_that_cant_be_checked_make_the_chat_unavailable() {
        let newer = files(r#"{"file":{"m.video":{"mime_types":{"*/*":2},"max_bitrate":1000000}}}"#);
        assert_eq!(
            reason(&newer, &[video()]).as_deref(),
            Some("This chat has limits on videos that can't be checked here")
        );
        // Captions and view-once limits don't touch what the extension sends.
        let unrelated = files(
            r#"{"file":{"m.image":{"mime_types":{"*/*":2},"caption":-2,"max_caption_length":1,"view_limited_types":[]}}}"#,
        );
        assert_eq!(reason(&unrelated, &[photo()]), None);
    }

    #[tokio::test]
    async fn the_selection_is_read_from_the_staged_files() {
        let dir = std::env::temp_dir().join(format!("sb-share-sel-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("0.png");
        std::fs::write(&path, vec![0u8; 1234]).unwrap();
        let staged = |path: &Path, mime: &str| ShareItem {
            path: path.to_string_lossy().into_owned(),
            mime_type: mime.to_owned(),
            file_name: "0.png".to_owned(),
            width: None,
            height: None,
            duration_ms: None,
            transaction_id: "t".to_owned(),
            label: Some("Photo 1".to_owned()),
        };
        let selected = Selected::all(&[staged(&path, "image/png")]).await.unwrap();
        assert_eq!((selected[0].kind, selected[0].size, selected[0].mime_type.as_str()), (Kind::Image, 1234, "image/png"));
        // What staging measured goes to the checks.
        let measured = ShareItem { width: Some(3), height: Some(2), duration_ms: Some(1500), ..staged(&path, "video/mp4") };
        let selected = Selected::all(&[measured]).await.unwrap();
        assert_eq!((selected[0].width, selected[0].height, selected[0].duration_ms), (Some(3), Some(2), Some(1500)));
        let gone = Selected::all(&[staged(&dir.join("gone.png"), "image/png")]).await.unwrap_err();
        assert!(format!("{gone:#}").contains("Photo 1 is gone"));
        assert!(Selected::all(&[staged(&path, "application/pdf")]).await.is_err());
        assert!(Selected::all(&[]).await.is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn chats_are_named_from_the_apps_cached_summaries() {
        use matrix_sdk_base::{store::StateChanges, RoomInfo};
        let dir = std::env::temp_dir().join(format!("sb-share-names-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        {
            let store = SqliteStateStore::open(&dir, Some("secret")).await.unwrap();
            let info = |id: &str, name: serde_json::Value| -> RoomInfo {
                serde_json::from_value(serde_json::json!({
                    "room_id": id,
                    "room_state": "Joined",
                    "notification_counts": {"highlight_count": 0, "notification_count": 0},
                    "summary": {"room_heroes": [], "joined_member_count": 2, "invited_member_count": 0},
                    "members_synced": true,
                    "last_prev_batch": null,
                    "sync_info": "FullySynced",
                    "encryption_state_synced": true,
                    "base_info": {
                        "avatar": null, "canonical_alias": null, "create": null, "dm_targets": [],
                        "encryption": null, "guest_access": null, "history_visibility": null,
                        "join_rules": null, "max_power_level": 100, "member_hints": null,
                        "name": null, "tombstone": null, "topic": null,
                    },
                    "cached_display_name": name,
                }))
                .unwrap()
            };
            let mut changes = StateChanges::default();
            changes.add_room(info("!a:demo.internal", serde_json::json!({"Calculated": "Sam Rivera"})));
            changes.add_room(info("!b:demo.internal", serde_json::json!("Empty")));
            changes.add_room(info("!c:demo.internal", serde_json::Value::Null));
            store.save_changes(&changes).await.unwrap();
        }
        let names = cached_names(&dir, "secret").await;
        assert_eq!(names.get("!a:demo.internal").map(String::as_str), Some("Sam Rivera"));
        assert_eq!(names.len(), 1, "no name for an empty or uncached one: {names:?}");
        assert!(cached_names(&dir, "wrong").await.is_empty());
        assert!(cached_names(&dir.join("missing"), "secret").await.is_empty());
        assert!(!dir.join("missing").exists(), "no store is created");
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn encrypted_rooms_check_the_encrypted_event_type() {
        assert_eq!(sent_event_type(true), MessageLikeEventType::RoomEncrypted);
        assert_eq!(sent_event_type(false), MessageLikeEventType::RoomMessage);
    }

    #[test]
    fn kinds_come_from_mime_types() {
        assert_eq!(kind_of("image/jpeg"), Some(Kind::Image));
        assert_eq!(kind_of("video/quicktime"), Some(Kind::Video));
        assert_eq!(kind_of("application/pdf"), None);
    }

    fn call(f: extern "C" fn(*const c_char) -> *mut c_char, request: &str) -> serde_json::Value {
        let request = CString::new(request).unwrap();
        let answer = f(request.as_ptr());
        let text = unsafe { CStr::from_ptr(answer) }.to_str().unwrap().to_owned();
        sb_share_free(answer);
        serde_json::from_str(&text).unwrap()
    }

    #[test]
    fn a_missing_store_asks_for_the_app_to_be_opened() {
        let dir = std::env::temp_dir().join(format!("sb-share-test-{}", std::process::id()));
        let request = serde_json::json!({
            "session_json": r#"{"homeserver_url":"http://127.0.0.1:9","session":{"user_id":"@a:b","device_id":"D","access_token":"t"}}"#,
            "passphrase": "p",
            "store_dir": dir.join("missing").to_string_lossy(),
            "items": [],
        });
        let answer = call(sb_share_chats, &request.to_string());
        assert_eq!(answer["error"], "Open Switchboard once to set up sharing");
        assert!(!dir.join("missing").exists(), "no store is created");
    }

    #[test]
    fn the_session_reads_as_the_app_stores_it() {
        let stored: StoredSession = serde_json::from_str(
            r#"{"homeserver_url":"http://127.0.0.1:9","session":{"user_id":"@a:b","device_id":"D","access_token":"t"}}"#,
        )
        .unwrap();
        assert_eq!(stored.session.meta.device_id.as_str(), "D");
    }

    #[test]
    fn bad_requests_answer_with_an_error() {
        assert!(call(sb_share_send, "not json")["error"].as_str().unwrap().contains("bad request"));
        let answer = sb_share_chats(std::ptr::null());
        let text = unsafe { CStr::from_ptr(answer) }.to_str().unwrap().to_owned();
        sb_share_free(answer);
        assert!(text.contains("no request"));
    }
}
