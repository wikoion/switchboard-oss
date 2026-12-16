"""Chats for the Share extension check, on the demo backend (demo.sh up).

    share_fixtures.py setup  HS DOMAIN OWNER AS_TOKEN OUT.json [RECEIVER_ID]
    share_fixtures.py events HS AS_TOKEN FIXTURES.json ROOM_KEY SINCE_TS [MEDIA_DIR]

`setup` makes nine chats between the owner and a fictional contact
(@share_receiver), each with a "Share " name so the check can find them:
  plain       joined, not encrypted, anything goes
  encrypted   joined, encrypted (the receiver's real device is invited too)
  invite      the owner is only invited
  readonly    joined, but the owner's power level can't send messages
  photos      joined, bridged to a network that takes photos but not videos
  pngonly     joined, bridged to a network that takes PNG photos only
  small       joined, bridged to a network that takes photos up to 1 KB
  narrow      joined, bridged to a network that takes photos up to 64 px wide
  short       joined, bridged to a network that takes photos, and videos
              of no length (max_duration 0, which mautrix enforces)
It writes the room IDs to OUT.json. RECEIVER_ID, when given, is a user with
a real device (core/examples/share_receiver.rs) to put in the encrypted chat.

`events` prints, as JSON, the media events sent in ROOM_KEY's chat since
SINCE_TS (milliseconds), each with the SHA-256 of its downloaded media as the
contact sees it, saved in MEDIA_DIR when given (its path is in the output)
for open_media.swift to decode. Encrypted events are listed by type only:
the receiver example decrypts those.
"""

import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ROOMS = ["plain", "encrypted", "invite", "readonly", "photos", "pngonly", "small", "narrow", "short"]


def caller(hs, token):
    def call(method, path, body=None, as_user=None, query=None, raw=False):
        q = dict(query or {})
        if as_user:
            q["user_id"] = as_user
        url = hs + path + ("?" + urllib.parse.urlencode(q) if q else "")
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {token}")
        req.add_header("Content-Type", "application/json")
        for attempt in range(5):
            try:
                with urllib.request.urlopen(req) as resp:
                    payload = resp.read()
                    if raw:
                        return payload
                    return json.loads(payload) if payload else {}
            except urllib.error.HTTPError as e:
                detail = e.read().decode()
                if e.code == 429 and attempt < 4:
                    time.sleep(1)
                    continue
                raise SystemExit(f"{method} {path}: HTTP {e.code}: {detail}")
    return call


def setup(hs, domain, owner, as_token, out, receiver_id=None):
    call = caller(hs, as_token)
    me = f"@{owner}:{domain}"
    contact = f"@share_receiver:{domain}"
    try:
        call("POST", "/_matrix/client/v3/register",
             {"type": "m.login.application_service", "username": "share_receiver"})
    except SystemExit as e:
        if "M_USER_IN_USE" not in str(e):
            raise
    call("PUT", f"/_matrix/client/v3/profile/{urllib.parse.quote(contact)}/displayname",
         {"displayname": "Sam Share"}, as_user=contact)
    rooms = {}
    for key in ROOMS:
        state = []
        invite = [me]
        # The contact creates the chat; newer room versions give creators
        # unlimited power and refuse them in "users".
        power = {"users": {me: 0}, "events_default": 0}
        if key == "encrypted":
            state.append({"type": "m.room.encryption", "state_key": "",
                          "content": {"algorithm": "m.megolm.v1.aes-sha2"}})
            if receiver_id:
                invite.append(receiver_id)
                power["users"][receiver_id] = 0
        if key == "readonly":
            power["events_default"] = 50
        # Support levels as mautrix has them: 2 full, 1 partial, 0 or below
        # not supported.
        features = {
            "photos": {"m.image": {"mime_types": {"image/*": 2}}},
            "pngonly": {"m.image": {"mime_types": {"image/png": 2}}, "m.video": {"mime_types": {"video/*": 2}}},
            "small": {"m.image": {"mime_types": {"image/*": 2}, "max_size": 1024}},
            "narrow": {"m.image": {"mime_types": {"image/*": 2}, "max_width": 64}},
            "short": {"m.image": {"mime_types": {"image/*": 2}},
                      "m.video": {"mime_types": {"video/*": 2}, "max_duration": 0}},
        }.get(key)
        if features:
            state.append({"type": "com.beeper.room_features", "state_key": "share-fixture",
                          "content": {"file": features}})
        body = {
            "preset": "private_chat",
            "name": f"Share {key}",
            "invite": invite,
            "initial_state": state,
            "power_level_content_override": power,
        }
        room = call("POST", "/_matrix/client/v3/createRoom", body, as_user=contact)["room_id"]
        if key != "invite":
            call("POST", f"/_matrix/client/v3/join/{urllib.parse.quote(room)}", {}, as_user=me)
        rooms[key] = room
    with open(out, "w") as f:
        json.dump({"rooms": rooms, "contact": contact}, f, indent=2)
    print(json.dumps(rooms, indent=2))


def events(hs, as_token, fixtures, key, since, media_dir=None):
    call = caller(hs, as_token)
    with open(fixtures) as f:
        fx = json.load(f)
    room = fx["rooms"][key]
    contact = fx["contact"]
    resp = call("GET", f"/_matrix/client/v3/rooms/{urllib.parse.quote(room)}/messages",
                as_user=contact, query={"dir": "b", "limit": "50"})
    found = []
    for ev in reversed(resp.get("chunk", [])):
        if ev.get("origin_server_ts", 0) < int(since):
            continue
        if ev["type"] == "m.room.encrypted":
            found.append({"type": ev["type"], "event_id": ev["event_id"], "sender": ev["sender"]})
            continue
        if ev["type"] != "m.room.message":
            continue
        content = ev.get("content", {})
        item = {"type": ev["type"], "msgtype": content.get("msgtype"), "event_id": ev["event_id"],
                "sender": ev["sender"], "body": content.get("body"),
                "mimetype": content.get("info", {}).get("mimetype")}
        url = content.get("url", "")
        if url.startswith("mxc://"):
            server, media = url[len("mxc://"):].split("/", 1)
            data = call("GET", f"/_matrix/client/v1/media/download/{server}/{media}",
                        as_user=contact, raw=True)
            item["sha256"] = hashlib.sha256(data).hexdigest()
            item["size"] = len(data)
            if media_dir:
                os.makedirs(media_dir, exist_ok=True)
                path = os.path.join(media_dir, f"{key}-{len(found)}-{content.get('body') or 'media'}")
                with open(path, "wb") as f:
                    f.write(data)
                item["path"] = path
        found.append(item)
    print(json.dumps(found))


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "setup":
        setup(*sys.argv[2:])
    elif mode == "events":
        events(*sys.argv[2:])
    else:
        raise SystemExit(__doc__)
