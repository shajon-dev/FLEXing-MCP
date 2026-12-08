# FLEXing MCP

GPL v3 or later; see [`../LICENSE-GPL`](../LICENSE-GPL). The tweak this drives is
BSD 3-clause, and [`../THIRD_PARTY_NOTICES.md`](../THIRD_PARTY_NOTICES.md) says why.

Drives [FLEX](https://github.com/FLEXTool/FLEX) from Claude Code (or any MCP client), so an
agent can read a running iOS app's view tree, its live object graph and its network traffic,
and change them while the app runs.

```
Claude Code (Mac)
  │ stdio MCP
src/main.py                     ← this directory
  │ newline-delimited JSON over TCP, 16 ports per device from 47300
  │   USB:  one iproxy per device → usbmuxd → 127.0.0.1 on the device
  │   Wi-Fi: straight to the phone's LAN address, with a token
FLEXBridge (inside libFLEX.dylib, inside the app)
  │ in-process Objective-C runtime
the app's UIKit hierarchy
```

FLEX runs inside the app, so this reaches further than an accessibility-tree tool: real class
names, ivars, properties you can write, methods you can call, the heap.

## The short way

`build.py` at the repo root builds the tweak and this server, and can ask a device
whether its bridge is answering:

```bash
./build.py --release
./build.py --install-mcp
./build.py --verify-only -u <UDID>
```

Getting the tweak onto a non-jailbroken device is left to whatever tooling you already
use for that, because it needs someone else's application and your device's own
certificate. `./build.py --verify-only` re-checks a bridge that is
already installed. Everything below is the same thing by hand.

Every run empties `packages/` first and renames theos's output to
`FLEXing-MCP-v<version>-rootless.deb`, so the signing step can never pick up a stale
artifact sitting next to the fresh one.

## Setup

### 1. Device side

The bridge ships inside `libFLEX.dylib`, so anything that already loads FLEX gets it.

**Jailbreak, TrollStore or rootless:** build and install the package. Every UI app gets a
bridge, SpringBoard included.

```bash
make package
```

**Non-jailbroken, injecting into an IPA:** put `libFLEX.dylib` and `FLEXing.dylib` in the
IPA's `Frameworks/` folder, add a load command for `FLEXing.dylib`, re-sign, sideload.
FLEXing looks for `Frameworks/libFLEX.dylib` next to the executable, so no path setup is
needed. You need a decrypted IPA: which in practice means an app you build yourself, or one
you decrypted on a jailbroken device.

**Simulator:**

```bash
cd libflex && make SIMULATOR=1
SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=$PWD/.theos/obj/iphone_simulator/debug/libFLEX.dylib \
  xcrun simctl launch --terminate-running-process booted <bundle-id>
```

Theos signs simulator builds with `Apple Development`. Without that identity in your
keychain the build fails at the signing step, after compiling and linking fine; ad-hoc
signing is enough for the simulator:

```bash
cd libflex && make SIMULATOR=1 TARGET_CODESIGN_FLAGS="--sign -"
```

The simulator shares the Mac's network stack, so skip `iproxy` entirely and point the server
straight at loopback: `FLEX_MCP_HOST=127.0.0.1`.

### 2. Mac side

```bash
cd mcp && uv sync
uv run pytest    # drives the server against a fake bridge; no device needed
```

```bash
../build.py --install-mcp

# or by hand, for Claude Code only:
claude mcp add flex-ui -- uv run --directory /path/to/FLEXing-MCP/mcp python src/main.py
```

`uv run` resolves the venv itself, so the client needs no activated environment
and no absolute path into one.

USB needs `iproxy`:

```bash
brew install libimobiledevice
```

### 3. Check it

Open the app you want to debug on the device, then ask the agent to run `list_apps`. The app
has to be in the **foreground**: iOS suspends background apps, which kills the socket.

## More than one device

Plug in as many as you like, or pair them for wireless sync and plug in none: usbmuxd carries
a network-paired device too, and each one gets its own `iproxy` and its own block of 16 Mac
ports, `47300-47315`, then `47316-47331`, because every device binds the same ports inside its
own copy of the app, so only the Mac side can differ. A device listed both ways is taken over
the cable, which is faster and does not go away when the phone leaves the network.

Those blocks are **stable**. The first time a phone is seen it is given a block, and that
pairing is kept in a small SQLite file, `~/.flexing-mcp/devices.db`, or wherever
`FLEX_MCP_STATE` points, so a port an agent was handed stays that phone's port across a
rescan, a reconnect and a server restart. Unplugging one phone does not shuffle the other.
The file also remembers each phone's name, hardware and iOS version, which is how `list_apps`
can name a device that has no app in the foreground. Delete it to start over; nothing is lost
but the pairing.

`list_apps` lists every app across every device with its `port`, `udid` and `hardware`
identifier (`iPhone17,2`). Use `hardware`, not `deviceModel`: since iOS 16 a sandboxed app is
handed the generic `"iPhone"` for both `deviceModel` and `deviceName`.

## The directory

The first port of each block, `47300` on the first device, is **reserved**. SpringBoard holds
it and keeps a directory: every app that loads FLEX binds a port above it and tells the
directory its bundle id, pid and port, again whenever it comes to the front, and an entry
whose process is gone is dropped when the directory is read.

That port is the one address on a phone that survives the app: SpringBoard is not jetsammed,
so it answers whether or not anything else does. The scan asks it instead of probing sixteen
ports, which is why an app does not drop out of one listing and back into the next while its
main thread is busy, and why a tool whose port stopped answering can find where that app went
and carry on.

An app iOS has suspended is in the directory but cannot answer: its socket went with it. Such
an app is listed as `answering: false` with a note saying to bring it to the foreground, and a
tool pointed at it is refused by name rather than failing on the socket a moment later. Two
things follow: `list_apps` shows apps that are *not* usable right now, which is the honest
answer, and a bundle id that matches both a sleeping app and a live one means the live one.
A device reached over the network rather than the cable refuses every port without a token,
and says so per device rather than looking absent.

Every tool's `app` argument takes a bundle id, an app name, a UDID, a port, or `bundle@udid`
for the same app on two phones. A bare bundle id that matches both is refused with the
candidates named rather than answered by whichever phone replied first.

Prefer `bundle@udid` to a port. The bridge binds the first free port in the block at launch, so
a port belongs to a launch rather than to an app, and a port freed by one app is handed to the
next: a stale one can land on a different app entirely, and every reply will look plausible.

## USB or Wi-Fi

**USB is the default and needs no configuration.** `iproxy` forwards the port range over
usbmuxd, which lands on the device's loopback interface: and the bridge trusts loopback
peers without a token. Nothing is exposed to the network.

**Wi-Fi** needs a token, because otherwise anyone on the network could read and write that
app's memory. Turn it on once over USB:

```
enable_wifi  host=192.168.1.42
```

That generates a token, stores it in the app's own Caches directory and switches this server
over. It needs the cable, because the bridge only accepts `set_token` from a loopback peer.

**Switching afterwards is `transport`**, which sends nothing to the device: `transport` alone
reports the mode, the host and whether a token is held, `transport mode=usb` goes back to the
cable, and `transport mode=wifi` returns to the network without repeating the host or the
token. That is the way back when the cable is gone — `enable_wifi` cannot help then — and the
way out when Wi-Fi has stopped answering, which `disable_wifi` cannot do while it is waiting
on a phone that has gone quiet. `disable_wifi` now lands this server on USB either way, so a
half-switched transport is not a state it can be left in.

To make Wi-Fi the default for later sessions, set it in the MCP server's environment:

| Variable | Meaning |
|---|---|
| `FLEX_MCP_HOST` | Phone's LAN address. Set = Wi-Fi mode; unset = USB. |
| `FLEX_MCP_TOKEN` | The token `enable_wifi` printed. |
| `FLEX_MCP_UDID` | Pin to one device. Unset, every attached device is driven. |
| `FLEX_MCP_IPROXY` | Path to `iproxy`, if it isn't on `PATH`. |
| `FLEX_MCP_STATE` | Where the device store lives. Default `~/.flexing-mcp/devices.db`. |

## Reading the class list

`find_instances`, `find_references`, `heap_summary` and `inspect_class` with a partial name all
read every loaded class, and asking libobjc for that list makes it realize all of them. A Swift
class can abort the process while being realized: it resolves a type reference lazily, the
resolution fails, and the Swift runtime calls `abort` inside libobjc, where there is nothing to
catch. Seen on Messenger during a video call, which loads a framework whose plugin types are
resolved on demand.

Nothing in the bridge can survive that, so it remembers it instead. The attempt is marked in the
app's Caches directory before the walk and the mark is removed after, and a mark found on the way
in means the last walk killed the app: the command then refuses and names the tools that answer
the same questions without the walk. `force=true` goes ahead anyway.

SpringBoard is refused without needing a mark, because it is the one process whose death is not
one app's. Walking its class list killed it on an iPhone SE and the phone crash-looped into safe
mode, so it never gets the single attempt every other app gets.

## Tools

31 of them, grouped by the question they answer. Each one answers a whole
question: `select_element` hands back the element, the stack of views under it
and every property, geometry, constraint and action in a single reply, rather
than making an agent chain four calls to assemble the same thing.

**Finding the app**: `list_apps` (start here), `app_info`, `transport`, `enable_wifi`, `disable_wifi`

**Seeing the screen**: `view_hierarchy`, `view_controllers`, `screenshot`, `accessibility_tree`

**Selecting, and the full dump**: `select_element`, `current_selection`, `element_details`, `why_not_visible`

**Finding an element**: `find_views`, `hit_test`

**Changing the app**: `get_property`, `set_property`, `call_method`, `tap`, `watch_property`

**Runtime and heap**: `inspect_class`, `find_instances`, `find_references`, `heap_summary`, `probe_keys`

**App state**: `user_defaults`, `browse_files`, `network_log`, `syslog`

**The device's screen**: `preview`, `flex_explorer`

In a ComponentKit app the tree is mostly unnamed `CKComponentHostingView` boxes, so every node
under one carries the component actually mounted in it, read out of that view's own
`-mountedLayout`. The ancestor chain answers it too, so `view_hierarchy { address }` says which
step CK owns without a second walk.

### The phone is an output

Nobody taps the device. Every tool that lands on a view outlines it there and
captions it with the command that found it, the instant the call returns,
`find_views "UIButton" - 20 matches` with twenty coloured outlines, or
`UIButton {(0, 0), (130, 60)} · Cart-tab-item` with one. Nothing is presented,
so there is nothing to dismiss and no Done button to find; the next command
simply replaces what is showing.

The preview is a window of its own that returns `nil` from `hitTest:`, so it
cannot take a touch from the app even by accident, and it is left out of every
hierarchy walk, so it never turns up in the tree it is drawing. The outlines are
glued to their views with a display link, so they stay put while the app scrolls
or animates.

FLEX's own screens are not off limits, they are just never *needed*, and when
you do want them they are commands like everything else: never a tap:

```
flex_explorer { action: "tree" }                      the hierarchy tree, at the selection
flex_explorer { action: "filter", text: "UIButton" }  typed into the tree's own filter bar
element_details { address }                           opens that row's ⓘ page, returns its rows
flex_explorer { action: "close" }                     puts it away
```

`tree` opens FLEX's view hierarchy tree scoped to whatever `select_element` last
selected, with that element highlighted, and answers with the rows it is
showing. `element_details` pushes the ⓘ page for an element onto it, Back to
the tree, exactly as tapping the row's info button does, and returns that
page's own rows alongside its reading, because the page differs by what it is
looking at: 437 rows for a `UIButton`, 261 for a `UILabel`, 83 and a *Push View
Controller* shortcut for a view controller. Pass `info_page: false` to read
without changing what the phone shows.

`select_element` sets FLEX's selection underneath whether or not the tree is
open, so a person who opens the explorer by hand finds what you picked.
`preview { action: "clear" }` leaves the screen as you found it; `preview
{ address }` points at something without reading it.

### The loop

A real app has thousands of views and tens of thousands of classes, so no tool
here tries to hand you the lot. The steps each stay small:

```
find_views      { query: "Cart-tab-item" }       ->  0x13ed09500        (433 B)
select_element  { address: "0x13ed09500" }      ->  the element        (13 KB)
flex_explorer   { action: "tree" }              ->  the tree, on screen (2 KB)
element_details { address: "0x13ed09500" }      ->  the ⓘ page + rows   (18 KB)
flex_explorer   { action: "close" }             ->  screen back to the app
```

**`select_element`** is the click that isn't one. Given an address or a screen
point it selects the element and hands back everything FLEX's ⓘ button would
show: geometry in view and window coordinates, safe-area insets, layer, flags,
superview and view-controller chains, accessibility, Auto Layout, gesture
recognizers, the responder chain, and for a control its state plus the
target/action pairs a tap would really run: for the Cart tab, `cartButton:` on
`My_Demo_App.CatalogViewController`. It also returns the stack of views under
that point, deepest last, the order FLEX's tree shows.

**`view_hierarchy` with an address** is the step after: that element's subtree,
plus the chain of views above it, so you can see where it sits without pulling
the window down.

**`element_details`** goes deeper on demand, and is also how you inspect
anything you did not select.

### Searching

Every screen's worth of data has a search, because reading all of it and
filtering on the Mac is how an agent fills its context with nothing:

| | |
|---|---|
| views | `find_views { query }`, one string across class, text, label and identifier, or any of them by name |
| FLEX's own tree | `flex_explorer { action: "filter" }`, its filter bar, typed into from here |
| accessibility | `accessibility_tree { contains }`, flat list of hits |
| classes | `inspect_class`, partial name searches, exact name reports |
| live objects | `find_instances`, `find_references` |
| an object's members | `element_details { name_contains }`, the whole chain, by name |
| the sandbox | `browse_files { find }`, recursive, by filename |
| preferences | `user_defaults { contains }`: key or value |
| HTTP traffic | `network_log { contains, method, status }` |
| the log | `syslog { contains }` |

Each of these draws its result on the phone as well as returning it.

### Why the replies stay small

Live property values are where the weight is: a `UIButton` reaches 493
properties once the chain is walked, nearly all of them `UIView`'s. So the dump
reads **the element's own class only** and tells you what the rest hold:

```json
"declaringClasses": {
  "UIButton":    { "properties": 86,  "ivars": 25 },
  "UIControl":   { "properties": 38,  "ivars": 5 },
  "UIView":      { "properties": 444, "ivars": 38 },
  "UIResponder": { "properties": 46,  "ivars": 1 }
}
```

Ask for one with `members="UIView"`, for everything with `members="all"`
(80 KB), or for counts alone with `members="none"`. Members come back as
`name -> value`, and an ivar that only backs a listed property is left out;
`verbose=true` restores the long form with owners and attribute strings.

Two more things keep replies honest: FLEX's own window is left out of every
walk, so once the explorer is open on the device its nav bar and table rows
don't come back as if they were the app's (`include_flex=true` if you are
debugging FLEX itself); and replies are serialised compactly, because indenting
the view tree of a plain app turns 18 KB into 100 KB of mostly whitespace.

## Layout

```
src/main.py       entry: stdio transport, signal handling
src/config.py     ports, limits, the mutable host/token/udid
src/errors.py     BridgeError (it refused) vs TransportError (nothing answered)
src/format.py     reply shaping and the size ceiling
src/params.py     the shared parameter types every tool builds from
src/bridge/       the wire: transport.py (iproxy), client.py (sockets), discovery.py (which apps)
src/tools/        one module per group, registered by tools/__init__.py
tests/            registry invariants, the layering rule, and an end-to-end run
```

Adding a tool means adding one `@mcp.tool()` function to one module in
`tools/`; nothing else in the server knows tool names. Its docstring is the
description an agent reads, and its type hints are the schema: there is no
separate schema to keep in step.

`uv run pytest` checks the registry (unique names, every argument described,
`app` present unless the tool is device-wide) and then drives the real server
over stdio against a fake bridge, so both run with no phone attached.

**`config.py`, `errors.py` and `bridge/` import only the standard library.**
`build.py` at the repo root reuses that layer with a bare `python3` and no venv,
so the protocol lives in one place instead of being written twice. A test
enforces it, because the breakage would otherwise show up on someone else's
machine rather than here.

## Limits worth knowing

- **`tap` is not a real touch.** It fires the target/action pairs a control or gesture
  recognizer holds. Anything that depends on real touch delivery, `touchesBegan:`, scroll
  physics, drag, won't happen. Pair this server with a WebDriverAgent-based one when you
  need genuine input.
- **`screenshot` is an in-app render** (`drawViewHierarchyInRect:`). Metal and OpenGL layers,
  `AVPlayer` video, DRM content, secure text fields, the keyboard and the status bar come
  back blank. For those you need framebuffer capture, which needs a jailbreak.
- **Foreground only.** iOS suspends a backgrounded app within seconds and the socket closes.
- **One bridge per port, 16 per device.** Inside the app the first to launch takes 47300, the
  next 47301, up to 16. On the Mac each device gets its own block of 16, the second phone
  answers on 47316-47331, so a port in a reply is always the Mac's. `list_apps` maps ports
  to bundle ids and devices.
- **`find_instances`, `find_references` and `heap_summary` lock the heap** while they walk it.
  They're fine to run, but they are not free and they are not fast.
- **The heap tools don't see every object.** They walk the malloc zones FLEX knows about, and
  some objects, app-private window subclasses among them, simply aren't in that set, so
  `find_instances` returns 0 for them even though the object is alive and `element_details`
  works fine on its address. Reach those through `view_hierarchy` instead.
- **Getters run, and some of them bite.** Reading a live property value means running its
  getter, which is arbitrary code. Objective-C exceptions are caught per property. A Swift
  getter that fails a precondition is not an exception at all: it compiles to `brk`, which
  arrives as SIGTRAP and would take the whole app down; a `RemoteUI` category on `UIView`
  did exactly that while describing a plain `UILabel`. Two things stop it now:
  - properties added to a class by a category in **another binary** are listed but not
    called, since that is where the Swift traps live (`risky_getters=true` calls them anyway);
  - every value read is wrapped in a signal guard, so a getter that traps returns
    `{"__error": "the getter raised SIGTRAP ..."}` and the session continues.

  The guard abandons the getter mid-flight, so anything it had allocated leaks and a lock it
  held stays held. That is a deliberate trade against losing the app, not a licence to read
  everything twice. A getter with side effects will still have them; `values=false` skips
  value reads entirely.

## When it doesn't answer

- **The app must be in the foreground.** iOS suspends a backgrounded app within
  seconds and the socket goes with it. This is the usual cause.
- **Check the device log**: the bridge says so when it binds:
  ```bash
  idevicesyslog -u <UDID> | grep FLEXBridge
  ```
  You want `[FLEXBridge] listening on 47300 for <bundle id>`.
- **Several devices?** Each gets its own port block and all of them are scanned, so this is
  normally not a problem. `list_apps` reports a `devices` list with any forward that failed.
  To work with one phone only, set `FLEX_MCP_UDID`.
- **A simulator can steal the port.** A simulator app shares the Mac's network stack, so
  its bridge binds 47300 *on the Mac* and `iproxy` then cannot. `xcrun simctl terminate
  booted <bundle id>` frees it.
- **Confirm the tunnel itself** by forwarding a port that always listens on a device:
  ```bash
  iproxy -u <UDID> 12345:62078 &   # 62078 is lockdownd
  nc -z 127.0.0.1 12345            # succeeds => usbmuxd is fine, so it's the bridge
  ```

## Why a BSD socket and not Network.framework

The first cut used `nw_listener`. Inside a sandboxed app with no local-network
entitlement it only ever came up on `en0`: NECP prohibits the other interfaces, and the
device log fills with `Interface <private> prohibited, cannot use interface option`.
Loopback is prohibited along with the rest, and loopback is exactly where usbmuxd
arrives, so USB could never work. A plain socket bound to `in6addr_any` has no such
policy layer and answers on every interface, loopback included. Don't "modernise" it
back.

## Security

The bridge gives full read/write access to the app's memory. That is the point of it, and the
reason for the token.

- Loopback (so: USB) is trusted without a token. Only processes on the phone, and usbmuxd over
  a cable you plugged in, can reach it.
- Everything else is refused until `set_token` runs over USB, and then has to present that
  token on every request.
- The token lives in the app's own Caches directory, so clearing the app's cache revokes it.
- `FLEX_BRIDGE_DISABLE=1` in the app's environment stops the bridge from starting at all.

Don't ship a build with this in it.

## Verified on

An iPhone 13 (iOS 27.2.1), FLEXing injected into a re-signed IPA with cyan + zsign and
installed with devicectl, against the Sauce Labs demo app: all tools of that build exercised over
USB through the real MCP server, with the app's pid unchanged afterwards.

The preview checked on the device with nobody touching it: `find_views class=UIButton`
drew twenty outlines at once under the caption `find_views "UIButton" - 20 matches`;
`select_element` on the Cart tab outlined that one button and captioned it
`UIButton {(0, 0), (130, 60)} · Cart-tab-item`; `hit_test` outlined the stack at the
point; `set_property alpha=0.35` showed the change as it happened. A hierarchy walk
taken while all of it was on screen does not contain the preview window.

The directory and the transports on an iPhone SE (iOS 18.6.1, jailbroken), with a live
Messenger video call running:

- `info` and `view_controllers` against Messenger answered in 0.01s each, and six
  consecutive scans during the call listed all ten registered apps every time, Messenger
  among them, in 0.00s. No reset and nothing dropping in and out. The top controller read
  `LSRTCModalCallScreenViewController`, in the key window at level 970.
- The directory took `47300` back immediately on a new SpringBoard after a respring, and
  apps re-registered themselves into it.
- Apps iOS had suspended, Spotlight and a Messenger notification extension among them, were
  listed as `answering: false`: asked anyway, such a port holds the connection open to the
  deadline, which is why nothing retries one.
- `enable_wifi` over USB put one token on every bridge on that phone, SpringBoard's
  included, and `view_controllers` then read Messenger over the LAN with no cable in the
  data path.

Two phones at once, one on USB and one paired for wireless sync, each answered on its own
block, and the network-paired one reported that it wanted a token rather than looking absent.

The signal guard checked the hard way: `members=all risky_getters=true` on a `UILabel`
runs all 428 getters in its chain, including `fontObserver`: the `RemoteUI` category
property that used to kill the app. It now comes back as
`{"__error": "the getter raised SIGTRAP ..."}`, the other 427 values read normally, and the
pid is unchanged after two full passes.

Also on an iOS 27.0 simulator.
