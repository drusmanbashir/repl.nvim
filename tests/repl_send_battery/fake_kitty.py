#!/usr/bin/env python3
"""Transport stop for the REPL send battery: stands in for the `kitty` CLI.

REPL_ROUTING.md § `M-x` cell-send contract. The product route ends in
`kitty @ --to <sock> send-text --match id:<N> --stdin` (vim-slime's kitty
target). Real kitty writes those stdin bytes verbatim to the window's pty
(`--stdin`: "the text is sent as is"; `--bracketed-paste` defaults to disable,
so the ESC[200~ wrapping is vim-slime's own). This stand-in records the same
bytes, one file per send-text call, and never touches a real kitty.

  @ ... ls          -> prints the tree in $BATTERY_FAKE_TREE (the bound REPL window)
  @ ... send-text   -> stdin bytes to $BATTERY_CAPTURE_DIR/send-NNN.bin
  anything else     -> logged to argv.log, exit 0 (no window is ever touched)

The route now talks to Kitty over its remote-control socket (repl.kitty_rpc),
not the CLI. `--battery-serve <path>` is the same stop on that transport: a
Unix socket at <path> speaking Kitty's `ESC P @kitty-cmd <json> ESC \\` frames.
  ls                -> replies with the tree in $BATTERY_FAKE_TREE
  send-text         -> base64 `data` of every frame on one connection (one
                       kitty_rpc.send_text call) to one send-NNN.bin
  anything else     -> logged to rpc.log; replies ok when a reply is expected

Cannot evidence: kitty's own pty write, key delivery, window focus.
"""
import base64
import json
import os
import socket
import sys
import threading


def capture_dir():
    path = os.environ["BATTERY_CAPTURE_DIR"]
    os.makedirs(path, exist_ok=True)
    return path


def log(argv):
    with open(os.path.join(capture_dir(), "argv.log"), "a", encoding="utf-8") as fh:
        fh.write(json.dumps(argv) + "\n")


def next_send_path():
    base = capture_dir()
    n = len([name for name in os.listdir(base) if name.startswith("send-")])
    return os.path.join(base, "send-%03d.bin" % (n + 1))


def main(argv):
    log(argv)
    if "ls" in argv:
        with open(os.environ["BATTERY_FAKE_TREE"], encoding="utf-8") as fh:
            sys.stdout.write(fh.read())
        return 0
    if "send-text" in argv:
        if "--stdin" not in argv:
            sys.stderr.write("fake kitty: send-text without --stdin is not modelled\n")
            return 3
        data = sys.stdin.buffer.read()
        with open(next_send_path(), "wb") as fh:
            fh.write(data)
        return 0
    return 0


PREFIX, SUFFIX = b"\x1bP@kitty-cmd", b"\x1b\\"
SEND_LOCK = threading.Lock()


def reply(conn, data=None):
    body = {"ok": True} if data is None else {"ok": True, "data": data}
    conn.sendall(PREFIX + json.dumps(body).encode() + SUFFIX)


def serve_connection(conn):
    buf, sent = b"", bytearray()
    with conn:
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
            while True:
                start = buf.find(PREFIX)
                end = buf.find(SUFFIX, start + len(PREFIX)) if start >= 0 else -1
                if end < 0:
                    break
                cmd = json.loads(buf[start + len(PREFIX):end])
                buf = buf[end + len(SUFFIX):]
                name, payload = cmd.get("cmd"), cmd.get("payload") or {}
                if name == "send-text":
                    sent += base64.b64decode(payload["data"].split(":", 1)[1])
                    continue
                with open(os.path.join(capture_dir(), "rpc.log"), "a", encoding="utf-8") as fh:
                    fh.write(json.dumps(cmd) + "\n")
                if cmd.get("no_response"):
                    continue
                if name == "ls":
                    with open(os.environ["BATTERY_FAKE_TREE"], encoding="utf-8") as fh:
                        reply(conn, fh.read())
                elif name == "get-text":
                    reply(conn, "")
                else:
                    reply(conn)
    if sent:
        with SEND_LOCK:
            with open(next_send_path(), "wb") as fh:
                fh.write(bytes(sent))


def serve(path):
    if os.path.exists(path):
        os.unlink(path)
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen(16)
    while True:
        conn, _ = server.accept()
        threading.Thread(target=serve_connection, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--battery-serve"]:
        serve(sys.argv[2])
    sys.exit(main(sys.argv[1:]))
