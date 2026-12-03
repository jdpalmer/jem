"""Content-Length JSON-RPC framing (LSP-style)."""

from __future__ import annotations

import json
import socket
from typing import Any


def encode_frame(message: dict[str, Any]) -> bytes:
    body = json.dumps(message, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    header = f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
    return header + body


def read_frame(sock: socket.socket, buf: bytearray) -> dict[str, Any]:
    """Read one framed message; leftover bytes stay in ``buf``."""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("connection closed while reading header")
        buf.extend(chunk)

    header, rest = bytes(buf).split(b"\r\n\r\n", 1)
    length: int | None = None
    for line in header.split(b"\r\n"):
        if line.lower().startswith(b"content-length:"):
            length = int(line.split(b":", 1)[1].strip())
            break
    if length is None:
        raise ValueError(f"missing Content-Length in {header!r}")

    while len(rest) < length:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("connection closed while reading body")
        rest += chunk

    body, leftover = rest[:length], rest[length:]
    buf.clear()
    buf.extend(leftover)
    return json.loads(body.decode("utf-8"))
