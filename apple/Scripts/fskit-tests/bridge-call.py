#!/usr/bin/env python3
"""Send one request to a running vfsbridge and print the reply (debugging).

    bridge-call.py [--variant] [op] [json-args]

The default op is debugGoroutines, which shows what a stuck bridge is doing.
The address and secret are read from the App Group container, as the FSKit
module reads them; --variant picks the FSKit test variant's container. The
handshake is the one in rclone-fork/librclone/vfsbridge/auth.go.
"""

import base64
import hashlib
import hmac
import json
import os
import socket
import struct
import sys


def read_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            sys.exit("the bridge closed the connection")
        data += chunk
    return data


def call(sock, request_id, op, args=None):
    body = {"id": request_id, "op": op}
    if args is not None:
        body["args"] = args
    raw = json.dumps(body).encode()
    sock.sendall(struct.pack(">I", len(raw)) + raw)
    (length,) = struct.unpack(">I", read_exact(sock, 4))
    return json.loads(read_exact(sock, length))


def main():
    argv = sys.argv[1:]
    group = "group.com.blainemiller.ReSpace"
    if argv[:1] == ["--variant"]:
        group += ".fskittest"
        argv = argv[1:]
    op = argv[0] if argv else "debugGoroutines"
    args = json.loads(argv[1]) if len(argv) > 1 else None

    # ES_BRIDGE_DIR points somewhere else, for trying this against a test bridge.
    directory = os.environ.get("ES_BRIDGE_DIR") or os.path.expanduser(
        "~/Library/Group Containers/" + group)
    with open(os.path.join(directory, "fskit-bridge-addr")) as f:
        host, port = f.read().strip().rsplit(":", 1)
    with open(os.path.join(directory, "fskit-bridge-key")) as f:
        secret = bytes.fromhex(f.read().strip())
    port = int(port)

    def proof(label, client_nonce, server_nonce):
        message = label + b"\0" + struct.pack(">H", port) + client_nonce + server_nonce
        return hmac.new(secret, message, hashlib.sha256).digest()

    with socket.create_connection((host.strip("[]"), port), timeout=30) as sock:
        client_nonce = os.urandom(32)
        hello = call(sock, 1, "hello", {"nonce": base64.b64encode(client_nonce).decode()})
        server_nonce = base64.b64decode(hello["result"]["nonce"])
        expected = proof(b"es-vfsbridge/1 server", client_nonce, server_nonce)
        if not hmac.compare_digest(expected, base64.b64decode(hello["result"]["proof"])):
            sys.exit("whatever is listening on that port is not the bridge")
        mine = proof(b"es-vfsbridge/1 client", client_nonce, server_nonce)
        call(sock, 2, "auth", {"proof": base64.b64encode(mine).decode()})
        reply = call(sock, 3, op, args)

    result = reply.get("result")
    print(result if isinstance(result, str) else json.dumps(reply, indent=2))


if __name__ == "__main__":
    main()
