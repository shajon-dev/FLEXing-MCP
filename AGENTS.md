# AGENTS.md

Rules for working on FLEXing-MCP. Follow them as written.

## The project

A fork of the FLEXing tweak that opens FLEX in any app, with a command bridge
added so an MCP client can drive the app's UI from outside. Two halves:

- **`libFLEX.dylib`** carries upstream FLEX plus `FLEXBridge`, which listens on
  a socket inside the app and answers JSON commands. It runs **in process**, so
  it has the real UIKit tree, the ObjC runtime and the heap.
- **`mcp/`** is the MCP server on the Mac. It finds the app on any attached
  device, forwards commands over USB (`iproxy`) or Wi-Fi, and shapes replies for
  an agent's context.

Published at `shajon-dev/FLEXing-MCP`; see **Before you push**.

## Where the details are

This file is the rules. Everything else is in [`.agents/`](.agents/README.md),
by category: read the page before working in its area, and put new detail
there rather than here.

| Page | What |
|---|---|
| [`architecture/layout.md`](.agents/architecture/layout.md) | What each file and directory is |
| [`architecture/constraints.md`](.agents/architecture/constraints.md) | The in-process facts that cost real debugging time |
| [`build/building.md`](.agents/build/building.md) | Every make target, `build.py` and its flags |
| [`build/editor.md`](.agents/build/editor.md) | clangd, and why format-on-save is off |
| [`mcp/adding-a-capability.md`](.agents/mcp/adding-a-capability.md) | Adding a bridge command and the tool that calls it |
| [`mcp/multi-device.md`](.agents/mcp/multi-device.md) | Two phones at once: port blocks, UDIDs, which app a tool means |
| [`devices/working-with-devices.md`](.agents/devices/working-with-devices.md) | What the phone does to you while you drive it |

## Comments: at most 20 percent

- **No implementation file is more than 20 percent comments**, counted against
  its non-blank lines. The project is 80 percent code. Headers are the exception:
  they are the interface, so their doc comments do not count against this.
- Explain **why**, not what. The code already says what.
- A constraint that is not obvious from the code is worth a line. An
  explanation of syntax is not.
- Keep them short. More than about eight lines means it is a design note, and
  belongs in `.agents/` or a commit message instead.
- Do not narrate the investigation: no earlier attempts, no measurements from a
  debugging session, no "this used to be", no log excerpts.
- No comment is nothing to fix on its own. A file at 1 percent that reads
  clearly is finished; do not pad it to reach a number.

## Before you call anything done

- `make` must compile the tweak, and `make -C libflex` the dylib.
- `cd mcp && uv run pytest` must pass every check. It runs the server over real
  stdio against a fake bridge: 30 tools declared, schemas well formed, replies
  framed, oversized replies reported rather than truncated.
- `ruff check .` and `ruff format --check .` from the repo root must be clean.
  One `ruff.toml` at the root covers `build.py` and `mcp/` both, so run it from
  there rather than inside `mcp/`.
- A new MCP tool needs a check in `mcp/tests/`. A tool that was never called
  once is not finished.
- Say which checks ran, and say plainly what was **not** verified. `pytest`
  never touches a phone, so a green run says nothing about the device.
- Verify on the device before claiming a command works. `./build.py --verify-only`
  exists for exactly this reason.

## Conventions

- 4 spaces in `.m`, `.h`, `.xm` and `.py`; tabs in the `Makefile`. Python is
  formatted by `ruff` at 100 columns, so there is nothing to argue about,
  except `build.py`, which `ruff.toml` excludes from the formatter (it is
  hand-wrapped, and reformatting it would bury every real diff) but still lints.
- Prefix everything the fork adds `FLEXBridge`. Upstream FLEX owns the `FLEX`
  prefix.
- **Two licences, and a new file must say which.** The tweak is BSD 3-clause,
  matching upstream; `mcp/` and `build.py` are GPL v3 or later. Put an
  `SPDX-License-Identifier` line at the top of every file you add, and do not
  move code across that line without saying so.
- Never edit a file inside `libflex/FLEX/`. It is a submodule pin, not our code.
- Private FLEX API is reached through a category in `FLEXBridgeCommands.m`, not
  by patching the submodule. Declare only the selectors actually used, and
  guard each one: a pin can move.
- **One version for the whole project.** `Version:` in `control` is the only
  copy: the dylib, the deb's name and the server's `serverInfo` all come from
  it. `mcp/pyproject.toml` declares `dynamic = ["version"]` and carries no
  number, so there is nothing to drift. A test checks both halves of that.
- `PORT_FIRST` / `PORT_COUNT` in `mcp/src/config.py` must match
  `FLEXBridgePortFirst` / `FLEXBridgePortCount` in `libflex/FLEXBridge.h`.
  Those are the only two copies, and a test checks the header. They are the
  device's ports; the Mac's are one block per device above them.
- **`config.py`, `errors.py` and `bridge/` import only the standard library.**
  The MCP SDK belongs to `main.py`, `format.py` and `tools/` alone. `build.py`
  adds `mcp/src` to its path and reuses that layer with a bare `python3`, so an
  import there breaks the build rather than the server. A test enforces it.
- The MCP server has one dependency, `mcp`. Keep it that way: an extra
  dependency is a new install step for every user. Schemas come from type hints,
  so there is no schema library to add.
- An error an agent reads must say what to do next, not only what failed.

## Before you push

This repository is public, so a push is publication and a force-push rewrites
what someone may already have.

- **Do not push, and do not open a pull request, unless asked.** `main` is the
  only branch, locally and on the remote.
- No absolute paths, UDIDs, bundle identifiers of other people's apps, tokens
  or certificate passwords in tracked files. `.env`-style local config stays
  gitignored.
- Upstream FLEX is BSD-3-Clause. Keep the notices in `THIRD_PARTY_NOTICES.md`
  verbatim and the attribution in `control` intact; the fork's own additions are
  credited beside them, not in place of them.
- `.venv/` is gitignored but `uv.lock` is tracked, so a clone of `mcp/` needs
  `uv sync` and then resolves to the versions this was tested against. Say so
  wherever install is documented.
- Read the commits you are about to publish, not just the diff.

## Commits

- One logical change per commit.
- Subject in the imperative, lowercase after the scope: `fix(bridge): ...`.
- The body says what changed and why, short and factual. The comment rules
  apply: no narration of attempts.
- Do not commit unless asked.

## Reporting

- Say what was verified and what was not. An honest "not verified" is worth
  more than a confident guess.
- Correct a wrong claim plainly and move on.
