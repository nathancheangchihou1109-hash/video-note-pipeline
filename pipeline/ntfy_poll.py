#!/usr/bin/env python3
# ntfy_poll.py
# Parse ntfy.sh newline-delimited JSON (fed on stdin) and print the message body
# (the shared URL) of every message newer than <last_ts>, one per line. Then write
# the newest seen timestamp to <state_path>. Networking is done by curl in the
# caller (macOS framework Python can't verify TLS certs); this only parses.
#
# usage: curl ... | ntfy_poll.py <last_ts> <state_path>

import sys
import json


def main():
    if len(sys.argv) < 3:
        sys.stderr.write("usage: ntfy_poll.py <last_ts> <state_path>\n")
        return 2

    try:
        last = int(float(sys.argv[1]))
    except Exception:
        last = 0
    state_path = sys.argv[2]

    data = sys.stdin.read()
    maxts = last
    urls = []
    for line in data.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except Exception:
            continue
        if msg.get("event") != "message":
            continue
        try:
            ts = int(msg.get("time", 0))
        except Exception:
            continue
        if ts <= last:
            continue
        body = (msg.get("message") or "").strip()
        if body:
            urls.append(body)
        if ts > maxts:
            maxts = ts

    for u in urls:
        print(u)

    try:
        with open(state_path, "w") as f:
            f.write(str(maxts))
    except Exception as e:
        sys.stderr.write(f"state write error: {e}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
