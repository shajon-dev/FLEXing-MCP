# SPDX-License-Identifier: GPL-3.0-or-later
"""Entry point: `python src/main.py`.

Stdout belongs to the MCP transport, so every line we write ourselves goes to
stderr.
"""

import signal
import sys
from pathlib import Path

import anyio
from mcp.server import MCPServer

from bridge import stop_transport
from config import config
from tools import register_all

#: The tweak's version is the whole project's version, so a reply can be matched
#: to the dylib that produced it. `control` is where dpkg reads it, so `control`
#: is the one copy; pyproject declares its own version dynamic and carries none.
_CONTROL = Path(__file__).resolve().parent.parent.parent / "control"


def _version() -> str:
    """Read from `control` rather than restated here. Absent only when the server
    was copied out of the repository on its own, which is not worth refusing to
    start over."""
    if not _CONTROL.is_file():
        return "unknown"
    for line in _CONTROL.read_text(encoding="utf-8").splitlines():
        if line.startswith("Version:"):
            return line.split(":", 1)[1].strip()
    return "unknown"


def build() -> MCPServer:
    mcp = MCPServer("flex-ui", version=_version())
    register_all(mcp)
    return mcp


def main() -> None:
    mcp = build()

    def shutdown(*_: object) -> None:
        stop_transport()
        sys.exit(0)

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, shutdown)

    # Through the public API on its own short-lived loop, rather than reaching
    # into the tool manager: this line is a convenience and must not be the
    # thing that breaks on an SDK upgrade.
    count = len(anyio.run(mcp.list_tools))
    print(f"[flex-mcp] ready ({config()['mode']}), {count} tools", file=sys.stderr, flush=True)
    try:
        mcp.run()
    finally:
        stop_transport()


if __name__ == "__main__":
    main()
