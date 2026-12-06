# Layout

A fork of the FLEXing tweak that opens FLEX in any app, with a command bridge
added so an MCP client can drive the app's UI from outside. Two halves, one in
the app and one on the Mac.

## In the app: `libFLEX.dylib`

- `libflex/FLEXBridge.{h,m}` the listener: socket, framing, token, handler
  registry.
- `libflex/FLEXBridgeCommands.m` every command (28 of them, each a
  `FLEX_CMD("name")` block). It runs **in process**, so it has the real UIKit
  tree, the ObjC runtime and the heap.
- `libflex/FLEXBridgePreview.{h,m}` the on-device overlay that outlines a
  selected view.
- `libflex/FLEX/` and `libreflex/Reflex/` are **git submodules**. Pins, not our
  code: never edit a file inside them.
- `Tweak.xm`, `SpringBoard.xm`, `Interfaces.h` the gesture tweak that opens
  FLEX.

Packaged as a rootless `.deb` for jailbroken devices, and injected into an IPA
for sideloading.

## On the Mac: `mcp/`

- `mcp/src/tools/*.py` the 27 MCP tools, grouped by area; `tools/__init__.py` is
  the registry, and `tools/_base.py` the `ask` / `guarded` plumbing every tool
  shares.
- `mcp/src/bridge/` the port scan (`discovery.py`), the socket (`client.py`) and
  iproxy (`transport.py`).
- `mcp/src/config.py`, `errors.py`, `format.py`, `params.py` the rest.
  `store.py` is the one piece of state that outlives a run: which phone owns
  which port block. `main.py` is the entry point.
- They are plain modules on a path, not an installed package: `pyproject.toml`
  sets `[tool.uv] package = false`, so `uv sync` installs the dependency and
  nothing of ours. This is also how `build.py` reaches the bridge layer with a
  bare `python3`.
- `mcp/tests/` the registry contracts, the layering rule, the two-device port
  arithmetic, and an end-to-end run of the whole server over stdio against a
  fake bridge.

## Root

- `build.py` the one build-and-verify loop. `Makefile` the theos build.
- `ruff.toml` one lint config for every Python here, `build.py` included.
- `AGENTS.md` the rules; `.agents/` this reference tree.
- `tmp/` and `packages/` gitignored working directories.
