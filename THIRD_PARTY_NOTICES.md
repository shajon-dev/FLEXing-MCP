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
| FLEX | [FLEXTool/FLEX](https://github.com/FLEXTool/FLEX), originally [Flipboard/FLEX](https://github.com/Flipboard/FLEX) | 2014-2016 Flipboard | BSD 3-clause | [`LICENSE-BSD`](LICENSE-BSD) |
| FLEXing | [NSExceptional/FLEXing](https://github.com/NSExceptional/FLEXing) | 2016 Tanner Bennett | BSD 3-clause | [`LICENSE-BSD`](LICENSE-BSD) |
| FMDB | [ccgus/fmdb](https://github.com/ccgus/fmdb) | 2008-2014 Flying Meat Inc. | MIT | [below](#licence-texts) |
| PonyDebugger | [square/PonyDebugger](https://github.com/square/PonyDebugger) | 2012 Square Inc. | Apache 2.0 | [below](#licence-texts) |

FLEX is the git submodule `libflex/FLEX`, pinned to a commit and never edited here.
FMDB and PonyDebugger arrive inside FLEX, under
`Classes/GlobalStateExplorers/DatabaseBrowser/` and `Classes/Network/PonyDebugger/`;
this project did not add them, and `libflex/Makefile` compiles their sources along with
the rest of FLEX. Their notices are reproduced verbatim below.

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

## 📄 Licence texts

Reproduced verbatim, which is what MIT and Apache 2.0 require of anyone who
redistributes the code they cover.

**FLEX and FLEXing** are BSD 3-clause. Both copyright lines and the conditions
are in [`LICENSE-BSD`](LICENSE-BSD), which carries upstream's own wording
unchanged, so they are not repeated here.

<details>
<summary><b>FMDB — MIT</b></summary>

```
FMDB
Copyright (c) 2008-2014 Flying Meat Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

</details>

<details>
<summary><b>PonyDebugger — Apache 2.0</b></summary>

This is the notice Square ships with the code, which is what FLEX vendors. The
full licence is at <https://www.apache.org/licenses/LICENSE-2.0>.

```
PonyDebugger
Copyright 2012 Square Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

   http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
```

</details>
