# 📜 Third-Party Notices

## Provenance

This project is a fork of **[FLEXing](https://github.com/FLEXTool/FLEXing)** by Tanner
Bennett, which opens **[FLEX](https://github.com/FLEXTool/FLEX)** in any app. The
overwhelming majority of the code here is theirs.

What this fork adds is **FLEXBridge**, a JSON command socket inside the dylib, and an
MCP server that drives it. Those live in files of their own, prefixed `FLEXBridge`, and
are under the same BSD 3-clause licence as the code they sit beside.

## Shipped in `libFLEX.dylib`

| Component | Copyright | Licence | Notice |
|---|---|---|---|
| FLEX | 2014-2016 Flipboard | BSD 3-clause | [`Licenses/FLEX_LICENSE`](Licenses/FLEX_LICENSE) |
| FLEXing | 2016 Tanner Bennett | BSD 3-clause | [`Licenses/FLEXing_LICENSE`](Licenses/FLEXing_LICENSE) |
| FMDB, via FLEX's database browser | 2008-2014 Flying Meat Inc. | MIT | [`Licenses/DatabaseBrowser_LICENSE`](Licenses/DatabaseBrowser_LICENSE) |
| PonyDebugger, via FLEX's network observer | 2012 Square Inc. | Apache 2.0 | [`Licenses/PonyDebugger_LICENSE`](Licenses/PonyDebugger_LICENSE) |

FLEX is vendored as the git submodule `libflex/FLEX`, pinned to a commit and never
edited here. FMDB and PonyDebugger are inside FLEX itself, not added by this project.

## Not shipped

| Component | Copyright | Licence | Note |
|---|---|---|---|
| Reflex | 2014-2016 Flipboard | BSD 3-clause | Submodule `libreflex/Reflex`. A separate subproject; nothing here depends on it and it is not in any package this repository builds. |

## MCP server dependency

| Package | Licence | Why |
|---|---|---|
| [`mcp`](https://pypi.org/project/mcp/) | MIT | The official Model Context Protocol SDK. The server's only runtime dependency, deliberately: every extra one is a new install step for whoever uses this. |

Exact resolved versions are pinned in [`mcp/uv.lock`](mcp/uv.lock), which is committed
so a clone resolves to the versions this was tested against.

`pytest` and `ruff` are development-only and are not part of any build output.

## Build tooling

Used to produce a package, not redistributed with it: [Theos](https://theos.dev),
[libimobiledevice](https://libimobiledevice.org), and
[uv](https://docs.astral.sh/uv/).

## Attribution in the package

`control` carries this fork's own `Package:` (`dev.shajon.flexing`), `Name:`,
`Maintainer:` and `Author:`: the last crediting Tanner Bennett for FLEXing and FLEX,
and naming FLEXBridge separately, so a fork is never mistaken for the original.
Upstream's `Depiction:` URLs were removed rather than inherited: they describe someone
else's package.

`.github/FUNDING.yml` still points upstream. That is deliberate.

## Corrections

If an attribution here is wrong or incomplete, open an issue. Getting this right
matters more than getting it quickly.
