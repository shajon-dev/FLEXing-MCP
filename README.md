<div align="center">
  <h1>FLEXing-MCP</h1>

  <p>
    <strong>Debug a running iOS app's UI from an AI agent: from inside the app.</strong><br>
    <em>FLEX runs in-process, so an agent reads the real UIView hierarchy, live property values, Auto Layout constraints, the Objective-C runtime and the heap: and can write to any of them while the app runs. No pixels, no accessibility tree.</em>
  </p>

  <p>
    <a href="LICENSE-BSD"><img alt="Tweak license" src="https://img.shields.io/badge/Tweak-BSD--3--Clause-blue.svg?style=flat-square"></a>
    <a href="LICENSE-GPL"><img alt="Server license" src="https://img.shields.io/badge/MCP%20server-GPL--3.0-blue.svg?style=flat-square"></a>
    <img alt="Platform" src="https://img.shields.io/badge/Platform-iOS%2015.0%2B-lightgrey.svg?style=flat-square">
    <img alt="Python" src="https://img.shields.io/badge/Python-3.11%2B-3776ab.svg?style=flat-square">
    <img alt="MCP tools" src="https://img.shields.io/badge/MCP%20tools-30-success.svg?style=flat-square">
  </p>
</div>

---

## ✨ Features

<table>
  <thead>
    <tr>
      <th align="center">Category</th>
      <th align="center">Tools &amp; behaviour</th>
    </tr>
  </thead>
  <tbody>
    <tr><td nowrap rowspan="5">🔍 <b>Read the UI</b></td><td><code>view_hierarchy</code>, the real view tree, with a node budget so a deep screen cannot flood the reply, and <code>hiddenOmitted</code> when it left nodes out</td></tr>
    <tr><td><b>ComponentKit aware</b>: every node in a CK subtree names the component mounted in it, read out of <code>-mountedLayout</code>, so twenty levels of <code>UIView</code> stop being anonymous</td></tr>
    <tr><td><code>view_controllers</code>, the controller tree, the top controller, and every window</td></tr>
    <tr><td><code>accessibility_tree</code>, labels, traits and values as VoiceOver sees them</td></tr>
    <tr><td><code>screenshot</code>, an in-app render, scaled and re-encoded before it leaves the device</td></tr>
    <tr><td nowrap rowspan="6">🎯 <b>Find an element</b></td><td><code>find_views</code>, by class, accessibility id, text or type, anywhere in the tree or under one element, with <code>exact</code> when a substring is too loose and a real <code>total</code> when the reply is truncated</td></tr>
    <tr><td><code>hit_test</code>, the whole stack of views under a point, deepest last</td></tr>
    <tr><td><code>select_element</code>, the element, the stack beneath it, and every property, geometry, constraint and action in one reply</td></tr>
    <tr><td><code>element_details</code>, the ⓘ page for an address, opened on the phone as you read it, by <code>sections</code> when the whole dump is too much</td></tr>
    <tr><td><code>current_selection</code>, what is selected now, and the explorer's state</td></tr>
    <tr><td><code>why_not_visible</code>, the first ancestor that hides an element, or what is covering it</td></tr>
    <tr><td nowrap rowspan="5">✍️ <b>Read and write live</b></td><td><code>get_property</code>, any property, including those only a getter can produce</td></tr>
    <tr><td><code>set_property</code>, write to a live object and watch the app react</td></tr>
    <tr><td><code>call_method</code>, invoke a selector with arguments</td></tr>
    <tr><td><code>tap</code>, fire a view's own action at a point or on an element: one action, not every recognizer, with <code>dry_run</code> to see first</td></tr>
    <tr><td><code>watch_property</code>, what keeps changing a property, and the stack of whoever set it</td></tr>
    <tr><td nowrap rowspan="5">🧬 <b>Runtime and heap</b></td><td><code>inspect_class</code>, methods, properties, ivars, protocols, superclass chain, instance size and owning image; each section capped and reporting what it cut</td></tr>
    <tr><td><code>find_instances</code>, every live object of a class, optionally calling a selector on each</td></tr>
    <tr><td><code>probe_keys</code>, which of a list of keys an object actually answers</td></tr>
    <tr><td><code>find_references</code>, what is holding an address alive</td></tr>
    <tr><td><code>heap_summary</code>, what the app is actually made of, by count</td></tr>
    <tr><td nowrap rowspan="4">🗄️ <b>App state</b></td><td><code>user_defaults</code>, read, write and remove, with substring search for a feature flag</td></tr>
    <tr><td><code>browse_files</code>, the app container and its databases, and the shared App Group containers a tweak's own log usually lives in</td></tr>
    <tr><td><code>network_log</code>, requests FLEX recorded, with bodies</td></tr>
    <tr><td><code>syslog</code>, the app's own log stream, filtered by text or sender, and honest about what it cannot carry</td></tr>
    <tr><td nowrap rowspan="2">📱 <b>On-device output</b></td><td><code>preview</code>, outline any element on the phone, captioned with the command that found it</td></tr>
    <tr><td><code>flex_explorer</code>, FLEX's own tree and ⓘ pages, opened, searched and closed by command</td></tr>
    <tr><td nowrap rowspan="7">🔌 <b>Devices</b></td><td><code>list_apps</code>, every app with a bridge open, on every attached device</td></tr>
    <tr><td><code>app_info</code>, bundle id, pid, hardware model, iOS version, screen, window count</td></tr>
    <tr><td><code>enable_wifi</code> / <code>disable_wifi</code>, put a token on every bridge on a phone, and take it off again</td></tr>
    <tr><td><code>transport</code>, read or switch USB and Wi-Fi mid-session, sending nothing to the device: it works with the cable out and the phone asleep</td></tr>
    <tr><td>Several phones at once: each gets its own <code>iproxy</code> and its own block of 16 Mac ports, remembered between runs</td></tr>
    <tr><td>Name an app as <code>bundle@udid</code>, or by bundle id alone: SpringBoard keeps a directory on a reserved port, so an app is still addressable after it is killed, jetsammed or reinstalled onto another port</td></tr>
    <tr><td>An app iOS has suspended is <b>named, not hidden</b>: it comes back as <code>answering: false</code> with the one thing to do about it, instead of looking like an app that was never there</td></tr>
  </tbody>
</table>

💡 **Nobody taps the phone.** Its screen is an output: every command outlines what it landed on and captions it with the command that found it, the instant the call returns. The overlay takes no touches and never appears in the hierarchy it draws.

---

## 🚀 Installation

Clone with submodules: they carry FLEX itself:

```bash
git clone --recursive https://github.com/shajon-dev/FLEXing-MCP.git
```

Register the MCP server with Claude Code and Claude Desktop:

```bash
./build.py --install-mcp
```

That runs `uv sync`, writes the `flex-ui` entry into both clients' config, backing each up first, and launches the server once to confirm it answers. Restart the client afterwards; a running one keeps its old server.

Then put the tweak on the device.

**Jailbroken**: build the package:

```bash
./build.py --release
```

Install the `.deb` it leaves in `packages/` with Sileo, Zebra or `dpkg -i`. Nothing else is needed; every app that loads FLEX opens a bridge on the first free port from 47301, and SpringBoard holds 47300 as a directory that knows where each of them is.

**Sideloading**: the same command leaves `FLEXing.dylib`, `libFLEX.dylib` and their two filter plists in `packages/`. Inject them into your own decrypted IPA and re-sign it with whatever tooling you already use for that. Ship the plists alongside: they are what keeps injection to the processes they name.

Signing and installing are deliberately not this project's job. They need someone else's application and your device's own certificate, neither of which belongs here.

Once the app is running, check the bridge is up:

```bash
./build.py --verify-only -u <UDID>
```

### ✅ Check it

Open the app you want to debug, then ask the agent to run `list_apps`.

> [!IMPORTANT]
> The app must be in the **foreground**. iOS suspends background apps, which closes the socket: this is the most common reason a scan finds nothing.

---

## 🛠️ Requirements & Building

macOS with [Theos](https://theos.dev) and the Xcode command line tools, [`uv`](https://docs.astral.sh/uv/), and Python 3.11+. For the USB path:

```bash
brew install libimobiledevice
```

That provides `iproxy` for the forward and `idevice_id` for driving several devices at once.

| Command | What it does |
|---|---|
| `make` | compile-check the tweak |
| `make -C libflex` | the dylib with the bridge |
| `make SIMULATOR=1` | an x86_64 + arm64 simulator build, no signing |
| `make mcp` | `uv sync` for the MCP server |
| `make mcp-test` | the server's own tests: no device needed |
| `make compile-commands` | `.clangd` for the editor, from your Theos SDK |
| `./build.py --package-only` | just the rootless `.deb` |
| `./build.py --release` | the `.deb`, both dylibs, the filter plists and `SHA256SUMS` |
| `./build.py --install-mcp` | register the MCP server with the Claude clients |
| `./build.py --verify-only` | just check that a bridge answers |

`build.py` empties `packages/` at the start of every run, so the signing step can never pick up a stale artifact beside a fresh one.

<details>
<summary><b>Code editor setup</b></summary>

Theos emits no compilation database, so clangd cannot resolve a single `#import` in `FLEXBridgeCommands.m`. Generate the flags instead:

```bash
make compile-commands
```

That writes a per-machine `.clangd` holding your Theos SDK, the project root, and all forty of FLEX's header directories. It is generated and never committed: every path in it is absolute to whoever's Theos install produced it. Re-run it after moving the FLEX submodule pin, which can add directories.

Logos sources are checked as plain Objective-C, so `%hook` and `%orig` still read as errors; that is expected. Keep format-on-save **off**: clang-format inserts a space after `%`, which breaks every Logos directive.

The MCP server's modules are plain modules on a path rather than an installed package, so they import by bare name. `pyrightconfig.json` and `.vscode/settings.json` both point the editor at `mcp/src` and `mcp/tests` for that reason. If your editor offers to make those imports relative, decline: there is no `__init__.py`, so a relative import fails at run time.

</details>

<details>
<summary><b>USB or Wi-Fi</b></summary>

USB is the default and needs nothing but the cable. `iproxy` forwards onto the device's loopback, and the bridge trusts a loopback peer without a token, so nothing is exposed to the network.

A phone paired for wireless sync is driven too, with no cable and no configuration: usbmuxd carries it, and the forward is set up the same way. That path does not land on the device's loopback, though, so the bridge treats it as remote and asks for a token, and `list_apps` says which device is in that state rather than leaving it out.

A token is what makes a non-loopback peer trusted, because otherwise anyone on that network could read and write the app's memory. Set it once over USB with `enable_wifi`, which gives every bridge on that device the same one, and clear it with `disable_wifi` when you are done. See [SECURITY.md](SECURITY.md).

| Variable | Meaning |
|---|---|
| `FLEX_MCP_HOST` | Phone's LAN address. Set means Wi-Fi; unset means USB. |
| `FLEX_MCP_TOKEN` | The token `enable_wifi` printed. |
| `FLEX_MCP_UDID` | Pin to one device. Unset, every attached device is driven. |
| `FLEX_MCP_IPROXY` | Path to `iproxy`, if it is not on `PATH`. |
| `FLEX_MCP_STATE` | Where the device store lives. Default `~/.flexing-mcp/devices.db`. |

</details>

---

## 🏗️ Project Architecture

```text
├── libflex
│   ├── FLEXBridge.{h,m}          # The listener: socket, framing, token, command registry
│   ├── FLEXBridgeCommands.m      # All 31 bridge commands, each a FLEX_CMD("name") block
│   ├── FLEXBridgePreview.{h,m}   # The on-device overlay that outlines a selected view
│   ├── libFLEX.x                 # A %ctor that starts the bridge
│   └── FLEX                      # Upstream submodule, a pin, never edited here
├── mcp                           # The MCP server on the Mac
│   ├── src
│   │   ├── main.py               # Entry point: build the server, register, run stdio
│   │   ├── config.py             # Ports, ceilings, environment
│   │   ├── errors.py             # BridgeError (it refused) vs TransportError (nothing answered)
│   │   ├── store.py              # Which phone owns which port block, kept between runs
│   │   ├── format.py             # Reply shaping and the size ceiling
│   │   ├── params.py             # The shared parameter vocabulary every tool draws on
│   │   ├── bridge/               # discovery (the port scan), client (the socket), transport (iproxy)
│   │   └── tools/                # The 30 MCP tools, grouped by area; __init__.py is the registry
│   └── tests                     # Registry contracts, the layering rule, two-device port
│                                 # arithmetic, and the whole server over real stdio
├── build.py                      # The one build-and-verify loop
├── ruff.toml                     # One lint config for every Python here, build.py included
├── AGENTS.md                     # The rules for working in this repository
└── .agents                       # The reference material behind them, by category
```

**Layering that is enforced, not just intended.** `config.py`, `errors.py`, `store.py` and `bridge/` import nothing but the standard library, which is what lets `build.py` reuse the bridge layer with a bare `python3` and no virtualenv. A test fails the build if anything under there reaches for the MCP SDK.

**Everything the fork adds is in files of its own** and prefixed `FLEXBridge`, so merging upstream stays straightforward. Private FLEX API is reached through a category rather than by patching the submodule, and every selector is guarded: a pin can move.

---

## 📚 Documentation

[`mcp/README.md`](mcp/README.md) documents every tool, the transport, and the limits worth knowing before you trust a reply: what `screenshot` cannot capture, which getters can take the app down and what stops them, and what the heap tools do not see.

[`AGENTS.md`](AGENTS.md) is the rules for working here. The reference material lives in [`.agents/`](.agents/README.md) by category: the layout, the in-process constraints that cost real debugging time, the build and editor setup, how to add a capability, and the multi-device design.

---

## 🔒 Security

The bridge gives full read and write access to the app it runs in. It listens on loopback only until you deliberately enable Wi-Fi, and the command that does so is itself refused from anywhere but loopback.

> [!WARNING]
> Never ship an app with this injected.

Read **[SECURITY.md](SECURITY.md)** for the threat model, what is stored and where, how to turn it off, and the disclaimer of warranty and liability.

---

## ⚖️ License

Two licences, one per half, and every source file says which with an `SPDX-License-Identifier` line:

| Covers | Licence |
|---|---|
| The tweak: `libflex/`, `Tweak.xm`, `SpringBoard.xm` | **[BSD 3-clause](LICENSE-BSD)** |
| The MCP server: `mcp/`, and `build.py` | **[GPL v3 or later](LICENSE-GPL)** |

The tweak matches upstream so merging stays straightforward; the server is new work that stands on its own. FLEX is by Flipboard and Tanner Bennett, FLEXing is by Tanner Bennett, and this is a fork of it: the overwhelming majority of the tweak is their code.

Why it is split that way, the provenance, and every upstream notice reproduced verbatim are in **[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)**.

---
<p align="center">
  <b>Copyright &copy; 2026 S. SHAJON</b>
</p>
