# SPDX-License-Identifier: GPL-3.0-or-later
"""Talking to the bridge inside the app: the socket, the port scan, and iproxy.

Standard library only, all three modules. build.py reuses this layer with a bare
python3 and no venv, so importing the MCP SDK anywhere under here breaks the build.
"""

from bridge.client import call
from bridge.discovery import devices, discover, forget, resolve, scanned
from bridge.transport import ensure_transport, stop_transport

__all__ = [
    "call",
    "devices",
    "discover",
    "ensure_transport",
    "forget",
    "resolve",
    "scanned",
    "stop_transport",
]
