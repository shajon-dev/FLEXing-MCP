# SPDX-License-Identifier: GPL-3.0-or-later
"""Runtime configuration, read once from the environment and mutable at run time
(enable_wifi switches transport mid-session).

Standard library only. build.py imports this without a venv.
"""

import os

#: Must match FLEXBridgePortFirst / FLEXBridgePortCount in libflex/FLEXBridge.h.
PORT_FIRST = 47300
PORT_COUNT = 16
PORTS = tuple(range(PORT_FIRST, PORT_FIRST + PORT_COUNT))

#: Replies land in an agent's context, so a huge one is a cost, not a feature.
MAX_TEXT = 100_000

_state = {
    "host": os.environ.get("FLEX_MCP_HOST") or None,
    "token": os.environ.get("FLEX_MCP_TOKEN") or None,
    "udid": os.environ.get("FLEX_MCP_UDID") or None,
    "iproxy_path": os.environ.get("FLEX_MCP_IPROXY") or "iproxy",
    "wifi": bool(os.environ.get("FLEX_MCP_HOST")),
}


def config() -> dict:
    """A copy, so a caller holding it cannot see a later enable_wifi."""
    return {**_state, "mode": "wifi" if _state["wifi"] and _state["host"] else "usb"}


def set_wifi(host: str | None, token: str | None) -> None:
    _state["host"] = host
    _state["token"] = token
    _state["wifi"] = bool(host)


def use_wifi(on: bool) -> None:
    """Switch transport and keep the credentials, so a trip over USB can be
    undone: forgetting them meant the only way back to Wi-Fi was enable_wifi,
    which needs the cable that was missing in the first place."""
    _state["wifi"] = on


def set_udid(udid: str | None) -> None:
    """Which device iproxy should forward from. The server takes it from the
    environment; build.py knows it only after parsing its arguments, which is
    after this module is imported."""
    _state["udid"] = udid


def port_range() -> str:
    """The scanned range as one string, for replies and error messages."""
    return f"{PORT_FIRST}-{PORT_FIRST + PORT_COUNT - 1}"
