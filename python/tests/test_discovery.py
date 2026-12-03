import json

from jem_rpc.discovery import Discovery, discover, discovery_path, load_discovery_file


def test_discovery_host_port():
    d = Discovery(pid=1, version="1", token="t", transport="tcp", address="127.0.0.1:9")
    assert d.host == "127.0.0.1"
    assert d.port == 9


def test_load_and_discover(tmp_path, monkeypatch):
    monkeypatch.setattr("jem_rpc.discovery.runtime_dir", lambda: tmp_path)
    path = discovery_path("rpc-test")
    path.parent.mkdir(parents=True)
    path.write_text(
        json.dumps(
            {
                "pid": 42,
                "version": "26.11.3",
                "token": "tok",
                "transport": "tcp",
                "address": "127.0.0.1:1234",
            }
        ),
        encoding="utf-8",
    )
    loaded = load_discovery_file(path)
    assert loaded.token == "tok"
    assert loaded.port == 1234

    monkeypatch.delenv("JEM_RPC", raising=False)
    monkeypatch.delenv("JEM_SOCKET", raising=False)
    monkeypatch.delenv("JEM_TOKEN", raising=False)
    d = discover(instance="rpc-test")
    assert d.address == "127.0.0.1:1234"
    assert d.token == "tok"

    monkeypatch.setenv("JEM_RPC", "127.0.0.1:9999")
    monkeypatch.setenv("JEM_TOKEN", "envtok")
    d2 = discover(instance="rpc-test")
    assert d2.address == "127.0.0.1:9999"
    assert d2.token == "envtok"
