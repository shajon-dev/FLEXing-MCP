# SPDX-License-Identifier: GPL-3.0-or-later
"""The registry. Adding a tool means adding it to one module below; nothing
else in the server knows the tool names.

Each module exposes `register(mcp)` rather than decorating at import time, so
importing a module has no side effects and the order here is the order
`tools/list` returns.
"""

from mcp.server import MCPServer

from tools import (
    devices,
    explorer,
    hierarchy,
    interaction,
    runtime,
    search,
    selection,
    state,
)

MODULES = (devices, hierarchy, selection, search, interaction, runtime, state, explorer)


def register_all(mcp: MCPServer) -> None:
    for module in MODULES:
        module.register(mcp)
