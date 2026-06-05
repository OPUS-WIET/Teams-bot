#!/usr/bin/env python3
"""Tiny TCP forwarder used by the entrypoint.

Chromium 131+ in this image binds the CDP HTTP/WS server to
127.0.0.1:9222 regardless of `--remote-debugging-address`. To make
CDP reachable from outside the container (so the host can `tool
browser --check` against http://localhost:9222), we run this
forwarder in the entrypoint. It listens on 0.0.0.0:<CDP_PORT> and
forwards every byte to 127.0.0.1:<CDP_PORT>.

This is intentionally simple — single-threaded, one connection at a
time. CDP tooling (Playwright) serialises its requests anyway, so the
contention is invisible in practice.
"""

import os
import select
import socket
import sys
import threading


def pipe(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def handle(client: socket.socket) -> None:
    upstream = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        upstream.connect(("127.0.0.1", int(os.environ.get("CDP_INTERNAL_PORT", "9223"))))
    except OSError as e:
        print(f"[forwarder] upstream connect failed: {e}", file=sys.stderr)
        client.close()
        return

    t1 = threading.Thread(target=pipe, args=(client, upstream), daemon=True)
    t2 = threading.Thread(target=pipe, args=(upstream, client), daemon=True)
    t1.start(); t2.start()
    t1.join(); t2.join()
    client.close()
    upstream.close()


def main() -> None:
    listen_port = int(os.environ.get("CDP_PORT", "9222"))
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("0.0.0.0", listen_port))
    sock.listen(64)
    print(f"[forwarder] listening on 0.0.0.0:{listen_port} -> "
          f"127.0.0.1:{os.environ.get('CDP_INTERNAL_PORT', '9223')}", flush=True)
    while True:
        client, _addr = sock.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
