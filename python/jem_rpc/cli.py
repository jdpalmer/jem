"""jem-rpc command-line entry point."""

from __future__ import annotations

import argparse
import json
import sys
from typing import Any

from .client import Client, JemRpcError


def _parse_args(pairs: list[str]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for item in pairs:
        if "=" not in item:
            raise SystemExit(f"expected key=value, got {item!r}")
        key, raw = item.split("=", 1)
        if raw in ("true", "True"):
            out[key] = True
        elif raw in ("false", "False"):
            out[key] = False
        else:
            try:
                if raw.isdigit() or (raw.startswith("-") and raw[1:].isdigit()):
                    out[key] = int(raw)
                else:
                    out[key] = raw
            except ValueError:
                out[key] = raw
    return out


def _print(data: Any) -> None:
    json.dump(data, sys.stdout, indent=2, ensure_ascii=False)
    sys.stdout.write("\n")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="jem-rpc", description="Talk to a running jem via JSON-RPC")
    p.add_argument("--instance", default=None, help="discovery instance name (default/env)")
    p.add_argument("--token", default=None, help="auth token (default: discovery / JEM_TOKEN)")
    p.add_argument("--address", default=None, help="host:port (default: discovery / JEM_RPC)")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("init", help="initialize session / show capabilities")
    sub.add_parser("list", help="command.list")
    sub.add_parser("buf", help="buffer.current")
    sub.add_parser("buffers", help="buffer.list")
    sub.add_parser("take", help="suggestion.take (pop one M-x agent note)")

    run_p = sub.add_parser("run", help="command.run")
    run_p.add_argument("name", help="command name")
    run_p.add_argument("--arg", action="append", default=[], metavar="KEY=VAL", help="args field")
    run_p.add_argument("-i", "--interactive", action="store_true", help="interactive prompts")
    run_p.add_argument("--n", type=int, default=None, help="universal argument n")
    run_p.add_argument("--f", action="store_true", help="universal argument flag")

    reply_p = sub.add_parser("reply", help="prompt.reply")
    reply_p.add_argument("id", type=int, help="prompt id")
    reply_p.add_argument("--value", default=None)
    reply_p.add_argument("--path", default=None)
    reply_p.add_argument("--yes", action="store_true")
    reply_p.add_argument("--no", action="store_true")
    reply_p.add_argument("--cancel", action="store_true")

    ns = p.parse_args(argv)
    try:
        with Client.connect(
            instance=ns.instance,
            token=ns.token,
            address=ns.address,
            initialize=True,
        ) as client:
            if ns.cmd == "init":
                _print(client.capabilities())
            elif ns.cmd == "list":
                _print(client.command_list())
            elif ns.cmd == "buf":
                _print(client.buffer_current())
            elif ns.cmd == "buffers":
                _print(client.buffer_list())
            elif ns.cmd == "take":
                _print(client.suggestion_take())
            elif ns.cmd == "run":
                args = _parse_args(ns.arg) if ns.arg else None
                result = client.run(
                    ns.name,
                    args=args,
                    interactive=ns.interactive,
                    n=ns.n,
                    f=True if ns.f else None,
                )
                _print(result)
            elif ns.cmd == "reply":
                yes = True if ns.yes else (False if ns.no else None)
                result = client.prompt_reply(
                    ns.id,
                    value=ns.value,
                    path=ns.path,
                    yes=yes,
                    cancelled=ns.cancel,
                )
                _print(result)
            else:
                raise SystemExit(f"unknown command {ns.cmd}")
    except FileNotFoundError as e:
        print(e, file=sys.stderr)
        return 2
    except JemRpcError as e:
        print(f"rpc error: {e}", file=sys.stderr)
        return 1
    except OSError as e:
        print(e, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
