"""Python client for jem's local JSON-RPC control plane."""

from .client import Client, JemRpcError, PromptRequired
from .discovery import Discovery, discover

__all__ = [
    "Client",
    "Discovery",
    "JemRpcError",
    "PromptRequired",
    "discover",
]

__version__ = "0.1.0"
