//! Turns matrix-sdk-ui values into the plain types in `api::types`.

use matrix_sdk::ruma::{
    events::room::message::MessageType, MilliSecondsSinceUnixEpoch, UserId,
};
use matrix_sdk_ui::timeline::{
    EventSendState, EventTimelineItem, LatestEventValue, MembershipChange, MsgLikeKind,
    Profile, TimelineDetails, TimelineItem as SdkItem, TimelineItemContent, TimelineItemKind as SdkKind,
    VirtualTimelineItem,
};

use crate::api::types::{
    BridgeStatus, EventBody, LinkPreview, EventItem, Preview, Reaction, ReplyPreview, SendState, ThreadSummary,
    TimelineItem,
    TimelineItemKind,
};

pub(crate) fn millis(ts: MilliSecondsSinceUnixEpoch) -> i64 {
    i64::from(ts.0)
}

fn profile_name(p: &TimelineDetails<Profile>) -> Option<String> {
    match p {
        TimelineDetails::Ready(p) => p.display_name.clone(),
        _ => None,
    }
}

fn profile_avatar(p: &TimelineDetails<Profile>) -> Option<String> {
    match p {
        TimelineDetails::Ready(p) => p.avatar_url.as_ref().map(|u| u.to_string()),
        _ => None,
    }
}

/// One line of text for a chat-list preview or a quoted reply.
pub(crate) fn content_text(content: &TimelineItemContent) -> String {
    match content {
        TimelineItemContent::MsgLike(m) => match &m.kind {
            MsgLikeKind::Message(msg) => match msg.msgtype() {
                MessageType::Image(_) => "📷 Photo".to_owned(),
                MessageType::Video(_) => "🎥 Video".to_owned(),
                MessageType::Audio(_) => "🎤 Audio".to_owned(),
                MessageType::File(f) => format!("📎 {}", f.body),
                MessageType::Location(_) => "📍 Location".to_owned(),
                MessageType::Emote(e) => format!("* {}", e.body),
                _ => msg.body().to_owned(),
            },
            MsgLikeKind::Sticker(_) => "Sticker".to_owned(),
            MsgLikeKind::Poll(p) => format!("📊 {}", p.fallback_text().unwrap_or_default()),
            MsgLikeKind::Redacted => "Message deleted".to_owned(),
            MsgLikeKind::UnableToDecrypt(_) => "Encrypted message".to_owned(),
            MsgLikeKind::Other(_) => "Unsupported message".to_owned(),
            MsgLikeKind::LiveLocation(_) => "📍 Live location".to_owned(),
        },
        TimelineItemContent::MembershipChange(c) => membership_text(
            c.display_name().as_deref(),
            c.user_id(),
            c.change(),
        ),
        TimelineItemContent::ProfileChange(_) => "Profile updated".to_owned(),
        _ => "Room updated".to_owned(),
    }
}

fn membership_text(name: Option<&str>, user: &UserId, change: Option<MembershipChange>) -> String {
    let who = name.map(str::to_owned).unwrap_or_else(|| user.localpart().to_owned());
    let what = match change {
        Some(MembershipChange::Joined | MembershipChange::InvitationAccepted) => "joined",
        Some(MembershipChange::Left) => "left",
        Some(MembershipChange::Invited) => "was invited",
        Some(MembershipChange::Kicked | MembershipChange::KickedAndBanned) => "was removed",
        Some(MembershipChange::Banned) => "was banned",
        _ => "changed membership",
    };
    format!("{who} {what}")
}

pub(crate) fn preview(value: LatestEventValue) -> Option<(Preview, i64)> {
    match value {
        LatestEventValue::None => None,
        LatestEventValue::Remote { timestamp, is_own, profile, content, .. } => Some((
            Preview {
                sender_name: profile_name(&profile),
                sender_avatar_mxc: profile_avatar(&profile),
                is_own,
                text: content_text(&content),
                sending: false,
                failed: false,
                is_membership: matches!(content, TimelineItemContent::MembershipChange(_)),
            },
            millis(timestamp),
        )),
        LatestEventValue::RemoteInvite { timestamp, inviter_profile, .. } => Some((
            Preview {
                sender_name: profile_name(&inviter_profile),
                sender_avatar_mxc: profile_avatar(&inviter_profile),
                is_own: false,
                text: "Invited you".to_owned(),
                sending: false,
                failed: false,
                is_membership: false,
            },
            millis(timestamp),
        )),
        LatestEventValue::Local { timestamp, profile, content, state, .. } => {
            use matrix_sdk_ui::timeline::LatestEventValueLocalState as S;
            Some((
                Preview {
                    sender_name: profile_name(&profile),
                    sender_avatar_mxc: profile_avatar(&profile),
                    is_own: true,
                    text: content_text(&content),
                    sending: matches!(state, S::IsSending),
                    failed: matches!(state, S::CannotBeSent),
                    is_membership: false,
                },
                millis(timestamp),
            ))
        }
    }
}

pub(crate) fn timeline_item(item: &SdkItem) -> TimelineItem {
    let kind = match item.kind() {
        SdkKind::Virtual(VirtualTimelineItem::DateDivider(ts)) => {
            TimelineItemKind::DateDivider { timestamp_ms: millis(*ts) }
        }
        SdkKind::Virtual(VirtualTimelineItem::ReadMarker) => TimelineItemKind::ReadMarker,
        SdkKind::Virtual(VirtualTimelineItem::TimelineStart) => TimelineItemKind::TimelineStart,
        SdkKind::Event(e) => TimelineItemKind::Event(event_item(e)),
    };
    TimelineItem { unique_id: item.unique_id().0.clone(), kind }
}

fn event_item(e: &EventTimelineItem) -> EventItem {
    let (thread, thread_root) = match e.content() {
        TimelineItemContent::MsgLike(m) => (
            m.thread_summary.as_ref().filter(|t| t.num_replies > 0).map(|t| {
                let latest = match &t.latest_event {
                    TimelineDetails::Ready(ev) => Some(ev),
                    _ => None,
                };
                ThreadSummary {
                    reply_count: t.num_replies,
                    latest_sender_name: latest.and_then(|ev| profile_name(&ev.sender_profile)),
                    latest_text: latest.map(|ev| content_text(&ev.content)),
                    latest_timestamp_ms: latest.map(|ev| millis(ev.timestamp)),
                }
            }),
            m.thread_root.as_ref().map(|id| id.to_string()),
        ),
        _ => (None, None),
    };
    let (body, reactions, reply_to, is_edited) = match e.content() {
        TimelineItemContent::MsgLike(m) => {
            let own = e.is_own();
            let me = own.then(|| e.sender().to_owned());
            let reactions = m
                .reactions
                .iter()
                .map(|(key, senders)| Reaction {
                    key: key.clone(),
                    count: senders.len() as u32,
                    by_me: senders.keys().any(|u| Some(u) == me.as_ref())
                        || senders.values().any(|r| r.send_state.is_some()),
                })
                .collect();
            let reply_to = m.in_reply_to.as_ref().map(|r| {
                let (sender_name, text) = match &r.event {
                    TimelineDetails::Ready(ev) => {
                        (profile_name(&ev.sender_profile), Some(content_text(&ev.content)))
                    }
                    _ => (None, None),
                };
                ReplyPreview { event_id: r.event_id.to_string(), sender_name, text }
            });
            // Bridges flag their own behind-the-scenes edits (a reel's still
            // swapped for the video, say) as not worth an "edited" mark.
            let quiet_edit = e
                .latest_json()
                .and_then(|raw| serde_json::from_str::<serde_json::Value>(raw.json().get()).ok())
                .is_some_and(|v| v["content"]["com.beeper.dont_render_edited"] == true);
            let edited = !quiet_edit && matches!(&m.kind, MsgLikeKind::Message(msg) if msg.is_edited());
            let body = match &m.kind {
                MsgLikeKind::Other(o) if o.event_type().to_string() == SEND_STATUS_TYPE => e
                    .original_json()
                    .and_then(|raw| send_status(raw.json().get()))
                    .unwrap_or_else(|| msg_like_body(&m.kind, None)),
                kind => msg_like_body(kind, e.original_json().map(|raw| raw.json().get())),
            };
            (body, reactions, reply_to, edited)
        }
        other => (EventBody::State { text: content_text(other) }, vec![], None, false),
    };

    let send_state = match e.send_state() {
        None | Some(EventSendState::Sent { .. }) => SendState::Sent,
        Some(EventSendState::NotSentYet { .. }) => SendState::Sending,
        Some(EventSendState::SendingFailed { error, is_recoverable }) => SendState::Failed {
            error: error.to_string(),
            recoverable: *is_recoverable,
        },
    };

    let latest = e.latest_json().and_then(|raw| latest_content(raw.json().get()));

    let read_by = e
        .read_receipts()
        .keys()
        .filter(|u| u.as_str() != e.sender().as_str())
        .map(|u| u.to_string())
        .collect();

    EventItem {
        event_id: e.event_id().map(|id| id.to_string()),
        transaction_id: e.transaction_id().map(|id| id.to_string()),
        can_reply: e.can_be_replied_to(),
        can_edit: e.is_editable(),
        sender: e.sender().to_string(),
        sender_name: profile_name(e.sender_profile()),
        sender_avatar_mxc: profile_avatar(e.sender_profile()),
        is_own: e.is_own(),
        timestamp_ms: millis(e.timestamp()),
        body,
        send_state,
        reactions,
        reply_to,
        is_edited,
        read_by,
        link_preview: e.latest_json().and_then(|raw| beeper_link_preview(raw.json().get())),
        unresolved_media: latest.as_ref().and_then(|c| c.get("com.beeper.unresolved_media")).map(|v| v.to_string()),
        external_url: latest.as_ref().and_then(|c| c["external_url"].as_str()).map(str::to_owned),
        thread,
        thread_root,
    }
}

/// The content as it stands now: an edit's `m.new_content`, else the
/// event's own.
fn latest_content(json: &str) -> Option<serde_json::Value> {
    let mut v: serde_json::Value = serde_json::from_str(json).ok()?;
    let mut content = v.get_mut("content")?.take();
    match content.get_mut("m.new_content") {
        Some(new) => Some(new.take()),
        None => Some(content),
    }
}

/// The first `com.beeper.linkpreviews` entry, or for an edit, the one in
/// `m.new_content`.
fn beeper_link_preview(json: &str) -> Option<LinkPreview> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    let content = v["content"].get("m.new_content").unwrap_or(&v["content"]);
    let p = content["com.beeper.linkpreviews"].as_array()?.first()?;
    let url = p["matched_url"].as_str().or_else(|| p["og:url"].as_str())?.to_owned();
    og_preview(url, p)
}

/// Reads Open Graph keys, as bridges and Synapse both use them.
pub(crate) fn og_preview(url: String, og: &serde_json::Value) -> Option<LinkPreview> {
    let text = |k: &str| og[k].as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
    let preview = LinkPreview {
        url,
        title: text("og:title"),
        description: text("og:description"),
        site_name: text("og:site_name"),
        image_mxc: text("og:image").filter(|i| i.starts_with("mxc://")),
    };
    (preview.title.is_some() || preview.description.is_some()).then_some(preview)
}

/// MSC3245: voice notes carry `org.matrix.msc3245.voice` in their content.
fn is_voice(json: &str) -> bool {
    serde_json::from_str::<serde_json::Value>(json)
        .ok()
        .is_some_and(|v| v["content"].get("org.matrix.msc3245.voice").is_some())
}

/// A photo, with the file name and type when the event gives them, so a
/// saved copy is named and typed after the original rather than its caption.
fn image_body(i: &matrix_sdk::ruma::events::room::message::ImageMessageEventContent) -> EventBody {
    use matrix_sdk::ruma::events::room::MediaSource;
    let info = i.info.as_deref();
    EventBody::Image {
        body: i.body.clone(),
        mxc: Some(match &i.source {
            MediaSource::Plain(u) => u.to_string(),
            MediaSource::Encrypted(f) => f.url.to_string(),
        }),
        width: info.and_then(|i| i.width).and_then(|w| u32::try_from(w).ok()),
        height: info.and_then(|i| i.height).and_then(|h| u32::try_from(h).ok()),
        filename: i.filename.clone().filter(|f| !f.trim().is_empty()),
        mimetype: info.and_then(|i| i.mimetype.clone()),
    }
}

fn msg_like_body(kind: &MsgLikeKind, raw_json: Option<&str>) -> EventBody {
    match kind {
        MsgLikeKind::Message(msg) => message_body(msg.msgtype(), raw_json),
        MsgLikeKind::Sticker(s) => EventBody::Sticker {
            body: s.content().body.clone(),
            mxc: match &s.content().source {
                matrix_sdk::ruma::events::sticker::StickerMediaSource::Plain(u) => Some(u.to_string()),
                matrix_sdk::ruma::events::sticker::StickerMediaSource::Encrypted(f) => Some(f.url.to_string()),
                _ => None,
            },
        },
        MsgLikeKind::Poll(p) => EventBody::Poll { question: p.fallback_text().unwrap_or_default() },
        MsgLikeKind::Redacted => EventBody::Redacted,
        MsgLikeKind::UnableToDecrypt(_) => EventBody::Encrypted,
        MsgLikeKind::Other(o) => EventBody::Unsupported { description: o.event_type().to_string() },
        MsgLikeKind::LiveLocation(_) => EventBody::Location { body: "Live location".to_owned() },
    }
}

/// An `m.room.message`'s body; `raw_json` is the event's, for keys the
/// message type doesn't model.
fn message_body(msgtype: &MessageType, raw_json: Option<&str>) -> EventBody {
    use matrix_sdk::ruma::events::room::MediaSource;
    let mxc = |s: &MediaSource| match s {
        MediaSource::Plain(u) => Some(u.to_string()),
        MediaSource::Encrypted(f) => Some(f.url.to_string()),
    };
    match msgtype {
        MessageType::Text(t) => EventBody::Text {
            body: t.body.clone(),
            formatted_html: crate::message_format::display_html(&t.body, t.formatted.as_ref()),
        },
        MessageType::Notice(n) => EventBody::Notice { body: n.body.clone() },
        MessageType::Emote(e) => EventBody::Emote { body: e.body.clone() },
        MessageType::Image(i) => image_body(i),
        MessageType::Video(v) => {
            let info = v.info.as_deref();
            EventBody::Video {
                body: v.filename.clone().unwrap_or_else(|| v.body.clone()),
                mxc: mxc(&v.source),
                mimetype: info.and_then(|i| i.mimetype.clone()),
                size: info.and_then(|i| i.size).map(|s| i64::from(s)),
                duration_ms: info.and_then(|i| i.duration).map(|d| d.as_millis() as i64),
                width: info.and_then(|i| i.width).and_then(|w| u32::try_from(w).ok()),
                height: info.and_then(|i| i.height).and_then(|h| u32::try_from(h).ok()),
                thumbnail_mxc: info.and_then(|i| i.thumbnail_source.as_ref()).and_then(mxc),
            }
        }
        MessageType::Audio(a) => {
            let info = a.info.as_deref();
            EventBody::Audio {
                body: a.filename.clone().unwrap_or_else(|| a.body.clone()),
                mxc: mxc(&a.source),
                mimetype: info.and_then(|i| i.mimetype.clone()),
                size: info.and_then(|i| i.size).map(|s| i64::from(s)),
                duration_ms: info.and_then(|i| i.duration).map(|d| d.as_millis() as i64),
                is_voice: raw_json.is_some_and(is_voice),
            }
        }
        MessageType::File(f) => {
            let info = f.info.as_deref();
            EventBody::File {
                name: f.filename.clone().unwrap_or_else(|| f.body.clone()),
                mxc: mxc(&f.source),
                mimetype: info.and_then(|i| i.mimetype.clone()),
                size: info.and_then(|i| i.size).map(|s| i64::from(s)),
            }
        }
        MessageType::Location(l) => EventBody::Location { body: l.body.clone() },
        other => EventBody::Unsupported { description: other.body().to_owned() },
    }
}

/// A message read from the server rather than from a timeline: `original`
/// is its event's JSON and `edits` its `m.replace` events' JSON, newest
/// first. The newest edit by the original's sender, of the same type, is
/// applied, as a timeline would. Only what the events say is filled in:
/// no sender name or avatar, reactions, reply, receipts or thread summary,
/// and it can't be replied to or edited from here.
pub(crate) fn fetched_item<'a>(
    original: &str,
    edits: impl IntoIterator<Item = &'a str>,
    own: &UserId,
) -> Option<TimelineItem> {
    use matrix_sdk::ruma::events::room::message::RoomMessageEventContentWithoutRelation;
    use serde_json::Value;
    let ev: Value = serde_json::from_str(original).ok()?;
    let event_id = ev["event_id"].as_str()?.to_owned();
    let sender = ev["sender"].as_str()?.to_owned();
    let event_type = ev["type"].as_str().unwrap_or_default();
    let redacted = ev["unsigned"]["redacted_because"].is_object();
    let edit = if redacted {
        None
    } else {
        edits.into_iter().find(|json| {
            serde_json::from_str::<Value>(json).is_ok_and(|e| {
                let relation = &e["content"]["m.relates_to"];
                e["sender"] == ev["sender"]
                    && e["type"] == ev["type"]
                    && relation["rel_type"] == "m.replace"
                    && relation["event_id"] == ev["event_id"]
                    && e["content"]["m.new_content"].is_object()
            })
        })
    };
    let latest_json = edit.unwrap_or(original);
    let latest = latest_content(latest_json).unwrap_or(Value::Null);
    let body = match event_type {
        _ if redacted => EventBody::Redacted,
        "m.room.message" => match serde_json::from_value::<RoomMessageEventContentWithoutRelation>(latest.clone()) {
            Ok(content) => message_body(&content.msgtype, Some(original)),
            Err(_) => EventBody::Unsupported { description: event_type.to_owned() },
        },
        "m.room.encrypted" => EventBody::Encrypted,
        other => EventBody::Unsupported { description: other.to_owned() },
    };
    let quiet_edit =
        serde_json::from_str::<Value>(latest_json).is_ok_and(|v| v["content"]["com.beeper.dont_render_edited"] == true);
    let relation = &ev["content"]["m.relates_to"];
    let item = EventItem {
        event_id: Some(event_id.clone()),
        transaction_id: None,
        can_reply: false,
        can_edit: false,
        is_own: sender == own.as_str(),
        sender,
        sender_name: None,
        sender_avatar_mxc: None,
        timestamp_ms: ev["origin_server_ts"].as_i64().unwrap_or_default(),
        body,
        send_state: SendState::Sent,
        reactions: vec![],
        reply_to: None,
        is_edited: edit.is_some() && !quiet_edit,
        read_by: vec![],
        link_preview: beeper_link_preview(latest_json),
        unresolved_media: latest.get("com.beeper.unresolved_media").map(|v| v.to_string()),
        external_url: latest["external_url"].as_str().map(str::to_owned),
        thread: None,
        thread_root: relation["event_id"].as_str().filter(|_| relation["rel_type"] == "m.thread").map(str::to_owned),
    };
    Some(TimelineItem { unique_id: event_id, kind: TimelineItemKind::Event(item) })
}

#[cfg(test)]
pub(crate) fn timeline_item_kind_for_test(e: &EventTimelineItem) -> TimelineItemKind {
    TimelineItemKind::Event(event_item(e))
}

pub(crate) const SEND_STATUS_TYPE: &str = "com.beeper.message_send_status";

/// Reads a `com.beeper.message_send_status` event. Shows the bridge's
/// `message`, never `error`, which mautrix keeps for bug reports.
pub(crate) fn send_status(json: &str) -> Option<EventBody> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    let c = &v["content"];
    let for_event_id = c["m.relates_to"]["event_id"].as_str()?.to_owned();
    let status = match c["status"].as_str()? {
        "SUCCESS" => BridgeStatus::Delivered,
        "PENDING" => BridgeStatus::Pending,
        "FAIL_RETRIABLE" => BridgeStatus::Retriable,
        "FAIL_PERMANENT" => BridgeStatus::Failed,
        _ => return None,
    };
    let message = c["message"].as_str().filter(|m| !m.is_empty()).map(str::to_owned);
    Some(EventBody::SendStatus { for_event_id, status, message })
}

/// What a bridged room takes of one message type: one entry of the `file`
/// part of its `com.beeper.room_features`, decoded field for field as
/// mautrix's `FileFeatures` (maunium.net/go/mautrix event/capabilities.go)
/// declares it. Zero and absent mean the same, as mautrix omits zero values.
///
/// Fields this doesn't know are kept in `unknown` rather than dropped, so a
/// limit a newer bridge declares is seen as a limit that can't be checked,
/// never as no limit.
#[derive(Clone, Debug, Default, PartialEq, serde::Deserialize)]
pub(crate) struct FileFeatures {
    /// Support level by MIME type, which may be `type/*` or `*/*`. Levels
    /// follow mautrix: 2 full, 1 partial, 0 unsupported with a fallback, -1
    /// dropped, -2 rejected. With no list, no type is supported.
    #[serde(default)]
    pub mime_types: Option<std::collections::HashMap<String, i64>>,
    /// Whether a caption can go with the file, and how long.
    #[serde(default)]
    pub caption: Option<i64>,
    #[serde(default)]
    pub max_caption_length: Option<i64>,
    /// The largest file, in bytes.
    #[serde(default)]
    pub max_size: Option<i64>,
    /// The largest width and height, in pixels.
    #[serde(default)]
    pub max_width: Option<i64>,
    #[serde(default)]
    pub max_height: Option<i64>,
    /// The longest audio or video, in whole seconds. Unlike the others, a
    /// zero here is a limit: mautrix keeps it as a pointer.
    #[serde(default)]
    pub max_duration: Option<i64>,
    /// The view-once kinds the network takes.
    #[serde(default)]
    pub view_limited_types: Option<Vec<serde_json::Value>>,
    #[serde(flatten)]
    pub unknown: std::collections::BTreeMap<String, serde_json::Value>,
}

impl FileFeatures {
    /// The support level for a file sent as `mime`, looked up as mautrix's
    /// `GetMimeSupport` does: the exact type, then without parameters, then
    /// `type/*`, then `*/*`; a type not listed is rejected (-2).
    pub fn mime_level(&self, mime: &str) -> i64 {
        const REJECTED: i64 = -2;
        let Some(types) = &self.mime_types else { return REJECTED };
        let essence = mime.split(';').next().unwrap_or("").trim();
        let general = mime.find('/').filter(|&i| i > 0).map(|i| format!("{}/*", &mime[..i]));
        types
            .get(mime)
            .or_else(|| (essence != mime).then(|| types.get(essence)).flatten())
            .or_else(|| general.and_then(|g| types.get(&g)))
            .or_else(|| types.get("*/*"))
            .copied()
            .unwrap_or(REJECTED)
    }
}

/// Decodes the `file` part of `com.beeper.room_features` state content,
/// keyed by msgtype (`m.image`, `m.video`, ...). None when the record
/// can't be decoded: the content isn't an object, or any entry has a field
/// of the wrong type, as mautrix itself would fail to read it.
pub(crate) fn room_file_features(json: &str) -> Option<std::collections::HashMap<String, FileFeatures>> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    let c = v.get("content").unwrap_or(&v);
    if !c.is_object() {
        return None;
    }
    match c.get("file") {
        None | Some(serde_json::Value::Null) => Some(Default::default()),
        Some(files) => serde_json::from_value(files.clone()).ok(),
    }
}

/// Reads `com.beeper.room_features` state content.
pub(crate) fn room_features(json: &str) -> Option<crate::api::types::RoomFeatures> {
    let v: serde_json::Value = serde_json::from_str(json).ok()?;
    let c = v.get("content").unwrap_or(&v);
    let level = |k: &str| c[k].as_i64().unwrap_or(0) as i32;
    let flag = |k: &str| c[k].as_bool().unwrap_or(false);
    Some(crate::api::types::RoomFeatures {
        reply: level("reply"),
        thread: level("thread"),
        edit: level("edit"),
        delete: level("delete"),
        reaction: level("reaction"),
        allowed_reactions: c["allowed_reactions"]
            .as_array()
            .map(|a| a.iter().filter_map(|r| r.as_str().map(str::to_owned)).collect())
            .unwrap_or_default(),
        max_text_length: c["max_text_length"].as_u64().and_then(|n| u32::try_from(n).ok()),
        images: c["file"].get("m.image").is_some(),
        video: c["file"].get("m.video").is_some(),
        audio: c["file"].get("m.audio").is_some(),
        voice: c["file"].get("org.matrix.msc3245.voice").is_some(),
        files: c["file"].get("m.file").is_some(),
        typing_notifications: flag("typing_notifications"),
        read_receipts: flag("read_receipts"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_send_status() {
        let json = r#"{"type":"com.beeper.message_send_status","content":{"network":"whatsapp","m.relates_to":{"rel_type":"m.reference","event_id":"$abc"},"status":"FAIL_RETRIABLE","reason":"m.foreign_network_error","error":"internal detail","message":"Your message wasn't delivered"}}"#;
        match send_status(json) {
            Some(EventBody::SendStatus { for_event_id, status, message }) => {
                assert_eq!(for_event_id, "$abc");
                assert_eq!(status, BridgeStatus::Retriable);
                assert_eq!(message.as_deref(), Some("Your message wasn't delivered"));
            }
            other => panic!("{other:?}"),
        }
        assert!(send_status(r#"{"content":{"status":"WHAT"}}"#).is_none());
    }

    #[test]
    fn reads_beeper_link_previews() {
        let json = r#"{"content":{"body":"look https://example.com/x","com.beeper.linkpreviews":[{"matched_url":"https://example.com/x","og:title":"Example","og:description":"An example page","og:image":"mxc://switchboard.internal/abc","og:site_name":"Example Site"}]}}"#;
        let p = beeper_link_preview(json).unwrap();
        assert_eq!(p.url, "https://example.com/x");
        assert_eq!(p.title.as_deref(), Some("Example"));
        assert_eq!(p.image_mxc.as_deref(), Some("mxc://switchboard.internal/abc"));
        assert!(beeper_link_preview(r#"{"content":{"body":"x"}}"#).is_none());
        // Nothing worth showing without a title or description.
        assert!(beeper_link_preview(r#"{"content":{"com.beeper.linkpreviews":[{"matched_url":"https://x.y"}]}}"#).is_none());
    }

    #[test]
    fn a_fetched_stand_in_takes_its_senders_newest_edit() {
        let own = matrix_sdk::ruma::user_id!("@alex:demo.internal");
        let still = r#"{"type":"m.room.message","event_id":"$reel","sender":"@bridge:demo.internal","origin_server_ts":1700000000000,"content":{"msgtype":"m.image","body":"reel","url":"mxc://a/still","external_url":"https://www.instagram.com/reel/X/","com.beeper.unresolved_media":{"kind":"permanent"}}}"#;
        let edit = |id: &str, sender: &str, name: &str, quiet: bool| {
            format!(
                r#"{{"type":"m.room.message","event_id":"{id}","sender":"{sender}","origin_server_ts":1700000060000,"content":{{"msgtype":"m.video","body":"* reel","url":"mxc://a/{name}","com.beeper.dont_render_edited":{quiet},"m.new_content":{{"msgtype":"m.video","body":"reel","filename":"{name}.mp4","url":"mxc://a/{name}","info":{{"mimetype":"video/mp4"}}}},"m.relates_to":{{"rel_type":"m.replace","event_id":"$reel"}}}}}}"#
            )
        };
        let event = |item: TimelineItem| match item.kind {
            TimelineItemKind::Event(e) => e,
            other => panic!("{other:?}"),
        };

        // Not edited yet: the still, flagged as only a preview.
        let e = event(fetched_item(still, [], own).unwrap());
        assert!(matches!(&e.body, EventBody::Image { mxc: Some(m), .. } if m == "mxc://a/still"), "{:?}", e.body);
        assert_eq!(e.unresolved_media.as_deref(), Some(r#"{"kind":"permanent"}"#));
        assert_eq!(e.external_url.as_deref(), Some("https://www.instagram.com/reel/X/"));
        assert_eq!(e.event_id.as_deref(), Some("$reel"));
        assert!(!e.is_own && !e.is_edited);

        // The newest edit by the same sender wins; someone else's is ignored.
        let older = edit("$e1", "@bridge:demo.internal", "older", true);
        let newer = edit("$e2", "@bridge:demo.internal", "newer", true);
        let other = edit("$e3", "@mallory:demo.internal", "other", false);
        let e = event(fetched_item(still, [other.as_str(), newer.as_str(), older.as_str()], own).unwrap());
        match &e.body {
            EventBody::Video { body, mxc: Some(m), mimetype: Some(t), .. } => {
                assert_eq!((body.as_str(), m.as_str(), t.as_str()), ("newer.mp4", "mxc://a/newer", "video/mp4"));
            }
            other => panic!("{other:?}"),
        }
        assert_eq!(e.unresolved_media, None);
        assert_eq!(e.external_url, None);
        assert!(!e.is_edited, "the bridge asked for no edited mark");
        let loud = edit("$e4", "@bridge:demo.internal", "loud", false);
        assert!(event(fetched_item(still, [loud.as_str()], own).unwrap()).is_edited);

        // A deleted message stays deleted, whatever was edited into it.
        let gone = r#"{"type":"m.room.message","event_id":"$reel","sender":"@bridge:demo.internal","origin_server_ts":1,"content":{},"unsigned":{"redacted_because":{"type":"m.room.redaction"}}}"#;
        assert!(matches!(event(fetched_item(gone, [newer.as_str()], own).unwrap()).body, EventBody::Redacted));
        assert!(fetched_item("{}", [], own).is_none());
    }

    #[test]
    fn reads_unresolved_media_until_an_edit_resolves_it() {
        let reel = r#"{"content":{"msgtype":"m.image","body":"reel","external_url":"https://www.instagram.com/reel/X/","com.beeper.unresolved_media":{"kind":"permanent"}}}"#;
        let c = latest_content(reel).unwrap();
        assert_eq!(c["com.beeper.unresolved_media"]["kind"], "permanent");
        assert_eq!(c["external_url"], "https://www.instagram.com/reel/X/");
        let edit = r#"{"content":{"msgtype":"m.video","body":"* reel","m.new_content":{"msgtype":"m.video","body":"reel","url":"mxc://a/b"},"com.beeper.unresolved_media":{"kind":"permanent"}}}"#;
        assert!(latest_content(edit).unwrap().get("com.beeper.unresolved_media").is_none());
    }

    #[test]
    fn keeps_a_photos_file_name_and_type() {
        use matrix_sdk::ruma::events::room::message::ImageMessageEventContent;
        let captioned: ImageMessageEventContent = serde_json::from_str(
            r#"{"msgtype":"m.image","body":"Sunset at the pier","filename":"IMG_1.png","url":"mxc://x/1","info":{"mimetype":"image/png","w":800,"h":600}}"#,
        )
        .unwrap();
        match image_body(&captioned) {
            EventBody::Image { body, mxc, width, height, filename, mimetype } => {
                assert_eq!(body, "Sunset at the pier");
                assert_eq!(mxc.as_deref(), Some("mxc://x/1"));
                assert_eq!((width, height), (Some(800), Some(600)));
                assert_eq!(filename.as_deref(), Some("IMG_1.png"));
                assert_eq!(mimetype.as_deref(), Some("image/png"));
            }
            other => panic!("{other:?}"),
        }
        // Older events have neither; the app then reads the file itself.
        let bare: ImageMessageEventContent =
            serde_json::from_str(r#"{"msgtype":"m.image","body":"photo","url":"mxc://x/2"}"#).unwrap();
        match image_body(&bare) {
            EventBody::Image { filename, mimetype, .. } => assert_eq!((filename, mimetype), (None, None)),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn reads_room_features() {
        let json = r#"{"type":"com.beeper.room_features","state_key":"","content":{"id":"fi.mau.signal.capabilities","reply":2,"edit":2,"delete":2,"reaction":2,"reaction_count":1,"allowed_reactions":["👍","❤️"],"max_text_length":65536,"file":{"m.image":{"mime_types":{"image/jpeg":2}},"org.matrix.msc3245.voice":{"mime_types":{"audio/ogg":2}}},"typing_notifications":true,"read_receipts":true}}"#;
        let f = room_features(json).unwrap();
        assert_eq!((f.reply, f.edit, f.delete, f.reaction), (2, 2, 2, 2));
        assert_eq!(f.allowed_reactions, vec!["👍", "❤️"]);
        assert_eq!(f.max_text_length, Some(65536));
        assert!(f.images && f.voice && f.typing_notifications && f.read_receipts);
        assert!(!f.video && !f.audio && !f.files);

        let bare = room_features(r#"{"content":{"edit":-2}}"#).unwrap();
        assert_eq!(bare.edit, -2);
        assert!(!bare.images);
    }

    #[test]
    fn decodes_every_declared_file_limit() {
        // Every field of mautrix's FileFeatures, as a bridge sends it.
        let json = r#"{"content":{"file":{"m.video":{"mime_types":{"video/mp4":2,"video/*":1},"caption":2,"max_caption_length":1024,"max_size":16777216,"max_width":1920,"max_height":1080,"max_duration":30,"view_limited_types":[{"type":"view_once"}]}}}}"#;
        let video = &room_file_features(json).unwrap()["m.video"];
        assert_eq!(
            (video.caption, video.max_caption_length, video.max_size),
            (Some(2), Some(1024), Some(16_777_216))
        );
        assert_eq!((video.max_width, video.max_height, video.max_duration), (Some(1920), Some(1080), Some(30)));
        assert_eq!(video.view_limited_types.as_ref().map(Vec::len), Some(1));
        assert!(video.unknown.is_empty(), "{:?}", video.unknown);

        // A field mautrix doesn't (yet) declare is kept, not dropped.
        let newer = room_file_features(r#"{"file":{"m.image":{"mime_types":{"image/*":2},"max_frames":1}}}"#).unwrap();
        assert_eq!(newer["m.image"].unknown.get("max_frames"), Some(&serde_json::json!(1)));
        // Absent and null read the same.
        let bare = room_file_features(r#"{"file":{"m.image":{"max_size":null}}}"#).unwrap();
        assert_eq!(bare["m.image"], FileFeatures::default());

        assert!(room_file_features(r#"{"content":{"edit":2}}"#).unwrap().is_empty());
        assert!(room_file_features(r#"{"content":{"file":null}}"#).unwrap().is_empty());
        assert!(room_file_features("not json").is_none());
        assert!(room_file_features(r#"{"content":[]}"#).is_none());
        // A field of the wrong type makes the record unreadable, not unlimited.
        assert!(room_file_features(r#"{"file":{"m.video":{"max_duration":"30s"}}}"#).is_none());
        assert!(room_file_features(r#"{"file":{"m.video":{"max_size":1.5}}}"#).is_none());
        assert!(room_file_features(r#"{"file":{"m.video":[]}}"#).is_none());
    }

    #[test]
    fn mime_levels_are_looked_up_as_mautrix_does() {
        let files = room_file_features(
            r#"{"file":{"m.image":{"mime_types":{"image/jpeg":2,"image/png":-1,"image/*":1}},"m.file":{"mime_types":{"*/*":2}},"m.audio":{}}}"#,
        )
        .unwrap();
        let image = &files["m.image"];
        assert_eq!(image.mime_level("image/jpeg"), 2);
        assert_eq!(image.mime_level("image/jpeg; q=1"), 2, "parameters stripped");
        assert_eq!(image.mime_level("image/png"), -1, "an exact entry beats type/*");
        assert_eq!(image.mime_level("image/gif"), 1, "type/*");
        assert_eq!(image.mime_level("video/mp4"), -2, "not listed: rejected");
        assert_eq!(image.mime_level("IMAGE/JPEG"), -2, "case-sensitive, as mautrix's map is");
        assert_eq!(files["m.file"].mime_level("application/pdf"), 2, "*/*");
        assert_eq!(files["m.audio"].mime_level("audio/ogg"), -2, "no list: nothing supported");
    }
}
