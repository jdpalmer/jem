"""JSON-RPC client for a live jem instance."""

from __future__ import annotations

import socket
from typing import Any

from .discovery import Discovery, discover
from .framing import encode_frame, read_frame


class JemRpcError(RuntimeError):
    def __init__(self, code: int, message: str, data: Any = None):
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message
        self.data = data


class PromptRequired(JemRpcError):
    """Raised when a command needs a prompt and interactive handling was not used."""

    def __init__(self, prompt: dict[str, Any]):
        super().__init__(-32002, "needs_prompt", prompt)
        self.prompt = prompt


class Client:
    def __init__(self, discovery: Discovery, *, timeout: float = 5.0):
        self.discovery = discovery
        self._timeout = timeout
        self._sock: socket.socket | None = None
        self._buf = bytearray()
        self._next_id = 1
        self._authed = False

    @classmethod
    def connect(
        cls,
        *,
        instance: str | None = None,
        token: str | None = None,
        address: str | None = None,
        timeout: float = 5.0,
        initialize: bool = True,
    ) -> Client:
        disc = discover(instance=instance, token=token, address=address)
        client = cls(disc, timeout=timeout)
        client.open()
        if initialize:
            client.initialize()
        return client

    def open(self) -> None:
        if self._sock is not None:
            return
        sock = socket.create_connection(
            (self.discovery.host, self.discovery.port),
            timeout=self._timeout,
        )
        sock.settimeout(self._timeout)
        self._sock = sock
        self._buf.clear()
        self._authed = False

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            finally:
                self._sock = None
                self._authed = False
                self._buf.clear()

    def __enter__(self) -> Client:
        self.open()
        return self

    def __exit__(self, *exc: object) -> None:
        self.close()

    def call(self, method: str, params: dict[str, Any] | None = None) -> Any:
        self.open()
        assert self._sock is not None
        req_id = self._next_id
        self._next_id += 1
        msg: dict[str, Any] = {
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params if params is not None else {},
        }
        self._sock.sendall(encode_frame(msg))
        while True:
            resp = read_frame(self._sock, self._buf)
            if resp.get("id") != req_id:
                # Ignore stray messages; jem v1 is request/response.
                continue
            if "error" in resp:
                err = resp["error"]
                raise JemRpcError(
                    int(err.get("code", -1)),
                    str(err.get("message", "error")),
                    err.get("data"),
                )
            return resp.get("result")

    def initialize(self) -> Any:
        result = self.call("initialize", {"token": self.discovery.token})
        self._authed = True
        return result

    def capabilities(self) -> Any:
        return self.call("capabilities")

    def command_list(self) -> list[Any]:
        result = self.call("command.list")
        return list(result) if result is not None else []

    def run(
        self,
        name: str,
        *,
        args: dict[str, Any] | None = None,
        interactive: bool = False,
        n: int | None = None,
        f: bool | None = None,
    ) -> Any:
        params: dict[str, Any] = {"name": name}
        if args is not None:
            params["args"] = args
        if interactive:
            params["interactive"] = True
        if n is not None:
            params["n"] = n
        if f is not None:
            params["f"] = f
        return self.call("command.run", params)

    def prompt_reply(
        self,
        prompt_id: int,
        *,
        value: str | None = None,
        yes: bool | None = None,
        cancelled: bool = False,
        path: str | None = None,
        text: str | None = None,
    ) -> Any:
        params: dict[str, Any] = {"id": prompt_id}
        if cancelled:
            params["cancelled"] = True
        if yes is not None:
            params["yes"] = yes
        if value is not None:
            params["value"] = value
        if path is not None:
            params["path"] = path
        if text is not None:
            params["text"] = text
        return self.call("prompt.reply", params)

    def buffer_list(self) -> list[Any]:
        result = self.call("buffer.list")
        return list(result) if result is not None else []

    def buffer_current(self) -> Any:
        return self.call("buffer.current")

    def buffer_get(self, name: str | None = None) -> Any:
        params: dict[str, Any] = {}
        if name is not None:
            params["name"] = name
        return self.call("buffer.get", params)

    def suggestion_take(self) -> Any:
        """Pop one pending M-x agent suggestion, or None when the queue is empty."""
        return self.call("suggestion.take")
