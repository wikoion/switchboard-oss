"""Checks that received media opens, for the Share extension check.

    check_opened.py OPEN_MEDIA MESSAGES.json MSGTYPE...

MESSAGES.json is a list of received messages, as share_fixtures.py `events`
(file at "path") or share_receiver `verify` (one JSON object per line, file
at "media"."path") print them. The media messages in it have to be exactly
the MSGTYPEs given (m.image, m.video, in any order), and each file has to
decode as its kind with OPEN_MEDIA (open_media.swift): a photo to pixels, a
frame of a video. Prints what each decoded to; exits 1 otherwise.
"""
import json
import subprocess
import sys

KINDS = {"m.image": "image", "m.video": "video"}


def load(path):
    text = open(path).read().strip()
    if text.startswith("["):
        return json.loads(text)
    return [json.loads(line) for line in text.splitlines() if line.strip()]


def main(open_media, messages, *want):
    got = [m for m in load(messages) if m.get("msgtype") in KINDS]
    if sorted(m["msgtype"] for m in got) != sorted(want):
        sys.exit(f"got {[m['msgtype'] for m in got]}, wanted {list(want)}")
    for m in got:
        path = m.get("path") or (m.get("media") or {}).get("path")
        if not path:
            sys.exit(f"{m['msgtype']} wasn't downloaded: {m}")
        run = subprocess.run([open_media, path], capture_output=True, text=True)
        decoded = json.loads(run.stdout.strip() or "{}")
        if run.returncode != 0 or decoded.get("kind") != KINDS[m["msgtype"]]:
            sys.exit(f"{m['msgtype']} {m.get('body')} didn't open as {KINDS[m['msgtype']]}: {decoded or run.stderr}")
        size = f"{decoded['width']}x{decoded['height']}"
        extra = f", {decoded['duration_ms']} ms" if "duration_ms" in decoded else ""
        enc = " (encrypted)" if m.get("encrypted") else ""
        print(f"opened {m['msgtype']} {m.get('body')}{enc}: {decoded['kind']} {size}{extra}")


if __name__ == "__main__":
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    main(*sys.argv[1:])
