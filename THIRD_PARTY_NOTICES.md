# 📜 Third-Party Notices

Everything in this project that someone else wrote. Our own licences are in
[`LICENSE-BSD`](LICENSE-BSD) and [`LICENSE-GPL`](LICENSE-GPL).

## 🧬 What this is a fork of

| Repository | Role |
|---|---|
| [NSExceptional/FLEXing](https://github.com/NSExceptional/FLEXing) | The original, by Tanner Bennett |
| [PoomSmart/FLEXing](https://github.com/PoomSmart/FLEXing) | The maintained fork we forked from |

Most of the tweak is their code. This fork adds `libflex/FLEXBridge*` and `mcp/`.

## 📦 Compiled into `libFLEX.dylib`

> [!IMPORTANT]
> Not ours to relicense. These notices travel with anything built here.

| Component | Repository | Copyright | Licence | Notice |
|---|---|---|---|---|
| FLEX | [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX), originally [Flipboard/FLEX](https://github.com/Flipboard/FLEX) | 2014-2016 Flipboard | BSD 3-clause | [`FLEX_LICENSE`](Licenses/FLEX_LICENSE) |
| FLEXing | [NSExceptional/FLEXing](https://github.com/NSExceptional/FLEXing) | 2016 Tanner Bennett | BSD 3-clause | [`FLEXing_LICENSE`](Licenses/FLEXing_LICENSE) |
| FMDB | [ccgus/fmdb](https://github.com/ccgus/fmdb) | 2008-2014 Flying Meat Inc. | MIT | [`DatabaseBrowser_LICENSE`](Licenses/DatabaseBrowser_LICENSE) |
| PonyDebugger | [square/PonyDebugger](https://github.com/square/PonyDebugger) | 2012 Square Inc. | Apache 2.0 | [`PonyDebugger_LICENSE`](Licenses/PonyDebugger_LICENSE) |

FLEX is the git submodule `libflex/FLEX`, pinned to a commit and never edited here.
FMDB and PonyDebugger arrive inside FLEX, under
`Classes/GlobalStateExplorers/DatabaseBrowser/` and `Classes/Network/PonyDebugger/`;
this project did not add them, and `libflex/Makefile` compiles their sources along with
the rest of FLEX. The texts in [`Licenses/`](Licenses) are verbatim.

## 🐍 Used by the MCP server

| Package | Repository | Copyright | Licence |
|---|---|---|---|
| `mcp` | [modelcontextprotocol/python-sdk](https://github.com/modelcontextprotocol/python-sdk) | 2024 Anthropic, PBC | MIT |

The server's only runtime dependency, fetched by `uv sync` rather than vendored, and
pinned in [`mcp/uv.lock`](mcp/uv.lock). `pytest` and `ruff` are development-only and
ship in nothing.

## 🛠️ Used to build, never redistributed

[Theos](https://github.com/theos/theos) ·
[libimobiledevice](https://github.com/libimobiledevice/libimobiledevice) ·
[uv](https://github.com/astral-sh/uv)
