"""Locate a running jem instance via discovery file or env."""

from __future__ import annotations

import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class Discovery:
    pid: int
    version: str
    token: str
    transport: str
    address: str
    path: Path | None = None

    @property
    def host(self) -> str:
        host, _sep, _port = self.address.rpartition(":")
        if _sep and host.startswith("[") and host.endswith("]"):
            return host[1:-1]
        return host or "127.0.0.1"

    @property
    def port(self) -> int:
        _host, _sep, port = self.address.rpartition(":")
        if not _sep:
            raise ValueError(f"invalid address: {self.address!r}")
        return int(port)


def runtime_dir() -> Path:
    """Match jem/modc os_runtime_dir layout."""
    if sys.platform == "darwin":
        base = Path.home() / "Library" / "Caches"
    elif sys.platform == "win32":
        base = Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData" / "Local"))
    else:
        base = Path(os.environ.get("XDG_RUNTIME_DIR") or f"/tmp/runtime-{os.getuid()}")
    return base


def discovery_path(instance: str | None = None) -> Path:
    name = instance or os.environ.get("JEM_INSTANCE") or "default"
    return runtime_dir() / "jem" / f"{name}.json"


def load_discovery_file(path: Path) -> Discovery:
    data = json.loads(path.read_text(encoding="utf-8"))
    return Discovery(
        pid=int(data["pid"]),
        version=str(data.get("version", "")),
        token=str(data["token"]),
        transport=str(data.get("transport", "tcp")),
        address=str(data["address"]),
        path=path,
    )


def discover(
    *,
    instance: str | None = None,
    token: str | None = None,
    address: str | None = None,
) -> Discovery:
    """Resolve how to reach jem.

    Priority for address: explicit arg → ``JEM_RPC`` / ``JEM_SOCKET`` → discovery file.
    Token: explicit → ``JEM_TOKEN`` → discovery file.
    """
    addr = address or os.environ.get("JEM_RPC") or os.environ.get("JEM_SOCKET") or ""
    tok = token if token is not None else os.environ.get("JEM_TOKEN")
    path = discovery_path(instance)
    file_data: dict[str, Any] | None = None
    if path.is_file():
        file_data = json.loads(path.read_text(encoding="utf-8"))

    if not addr:
        if file_data is None:
            raise FileNotFoundError(f"jem discovery file not found: {path}")
        addr = str(file_data["address"])
        if tok is None:
            tok = str(file_data["token"])
        return Discovery(
            pid=int(file_data["pid"]),
            version=str(file_data.get("version", "")),
            token=str(tok or ""),
            transport=str(file_data.get("transport", "tcp")),
            address=addr,
            path=path,
        )

    if tok is None and file_data is not None:
        tok = str(file_data.get("token", ""))
    if not tok:
        raise ValueError("token required (JEM_TOKEN or discovery file)")

    pid = int(file_data["pid"]) if file_data else 0
    version = str(file_data.get("version", "")) if file_data else ""
    transport = str(file_data.get("transport", "tcp")) if file_data else "tcp"
    return Discovery(
        pid=pid,
        version=version,
        token=tok,
        transport=transport,
        address=addr,
        path=path if file_data else None,
    )
