import json
import socket
import threading

from jem_rpc.framing import encode_frame, read_frame


def test_encode_frame_roundtrip():
    msg = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"token": "t"}}
    raw = encode_frame(msg)
    assert raw.startswith(b"Content-Length:")
    assert b"\r\n\r\n" in raw
    body = raw.split(b"\r\n\r\n", 1)[1]
    assert json.loads(body) == msg


def test_read_frame_from_socket():
    server, client = socket.socketpair()
    payload = encode_frame({"jsonrpc": "2.0", "id": 2, "result": {"ok": True}})

    def send():
        server.sendall(payload)
        server.close()

    threading.Thread(target=send, daemon=True).start()
    buf = bytearray()
    client.settimeout(2)
    got = read_frame(client, buf)
    client.close()
    assert got["id"] == 2
    assert got["result"]["ok"] is True
