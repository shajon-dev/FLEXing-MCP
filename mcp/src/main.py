# SPDX-License-Identifier: GPL-3.0-or-later
"""Entry point: `python src/main.py`.

Stdout belongs to the MCP transport, so every line we write ourselves goes to
stderr.
"""

import signal
import sys
import tomllib
from pathlib import Path

import anyio
from mcp.server import MCPServer

from bridge import stop_transport
from config import config
from tools import register_all

_PYPROJECT = Path(__file__).resolve().parent.parent / "pyproject.toml"


def _version() -> str:
    """Read rather than restated here: nothing is installed, so pyproject is the
    only copy, and a second one would be the one that goes stale."""
    return tomllib.loads(_PYPROJECT.read_text())["project"]["version"]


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
