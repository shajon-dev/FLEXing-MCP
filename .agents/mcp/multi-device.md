# Two phones at once

Several devices can be plugged in and driven in the same session. The whole
problem is that they are indistinguishable from inside the app: every device
binds the same ports, in its own copy of the app, on its own loopback.

## Port blocks

`iproxy` forwards Mac `127.0.0.1:<port>` to the device's loopback: the one
interface the bridge trusts without a token. With two devices the device side
cannot differ, so the Mac side is what does:

- The device always binds `PORT_FIRST` upwards (`47300`, 16 ports).
- Each device gets a Mac block starting at `PORT_FIRST + slot * PORT_COUNT`.
  Two phones means `47300-47315` and `47316-47331`.
- One `iproxy` per device, each with its own `-u <udid>`.
- **The slot is remembered, not recomputed.** `store.py` keeps it in
  `~/.flexing-mcp/devices.db` (`FLEX_MCP_STATE` to move it), so a port an agent
  was handed stays that phone's port across a rescan, a reconnect and a restart,
  and unplugging one phone does not shuffle the other. `MAX_SLOTS` bounds how
  far the range can climb; past it the least recently seen device gives its block
  up. A pinned device (`FLEX_MCP_UDID`) always takes the first block instead,
  because `build.py` pins one and reports that range.

`ensure_transport()` in `mcp/src/bridge/transport.py` owns that mapping and
returns it. **A port in any reply is the Mac's, never the device's.**

Consequences worth knowing:

- **`iproxy` must be killed before each run** (`pkill -f iproxy`), or the
  forward fails with `Address already in use`.
- One phone failing to forward is reported per device and the others keep
  working. Every phone failing is the transport being down, and raises.
- A device that is unplugged, or whose `iproxy` died, or that has moved to a
  different block after a rescan, has its forward torn down rather than left to
  hold ports nothing scans.
- `FLEX_MCP_UDID` pins a single device and skips enumeration. That is what
  `build.py` does, and it is also the fallback when `idevice_id` is not
  installed: one phone then behaves exactly as it always did.
- Wi-Fi mode is one host and therefore one device, at `PORT_FIRST` with no
  forward at all.

## Which app a tool means

`list_apps` is the index: it reports every app with a bridge open across every
device, each with its Mac `port`, its `udid`, and the `hardware` identifier
(`iPhone17,2`) that actually distinguishes two phones: `deviceModel` is
`"iPhone"` on all of them, and `deviceName` is only honest in a system process.
Its `devices` list names every forwarded phone, from the store, whether or not
anything on it answered.

Every other tool's `app` argument accepts a bundle id or part of one, an app
name, a UDID, or a port, and may be omitted when exactly one app is listed.
`resolve()` matches all of them and then:

- one match wins;
- **several matches raise**, naming each with its hardware, because the same app
  on two phones is told apart only by its port. It never picks whichever device
  answered first.

## Scanning

`discover()` probes every block in parallel and caches for three seconds: long
enough that a burst of tool calls scans once, short enough that bringing another
app to the foreground shows up without anyone asking. `list_apps(rescan=true)`
drops the cache and re-enumerates the devices too.
