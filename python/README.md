# jem-rpc (Python)

Pip-installable client for [jem](../README.md)'s local JSON-RPC control plane.

Other language connectors can live alongside this under `python/` later (or as
sibling packages); this tree is the Python one.

## Install

From the jem repo:

```bash
pip install -e ./python
```

Or once published: `pip install jem-rpc`.

## Usage

```python
from jem_rpc import Client

with Client.connect() as c:  # discovery file / env
    c.initialize()
    print(c.command_list()[:3])
    c.run("find-file", args={"path": "/tmp/x.txt"})
    print(c.buffer_current())
```

CLI:

```bash
jem-rpc init
jem-rpc list
jem-rpc run find-file --arg path=/tmp/x.txt
jem-rpc buf
jem-rpc take   # suggestion.take — pop one M-x agent note
```

Discovery defaults to the platform runtime dir (`…/jem/<instance>.json`),
overridable with `JEM_INSTANCE`, `JEM_TOKEN`, `JEM_RPC` / `JEM_SOCKET`
(host:port), matching jem.
