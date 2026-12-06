# 🔒 Security Policy

## What this tool actually gives away

FLEXBridge runs **inside** the app and answers JSON commands. Anything the app can
reach, the bridge can read and write: the view hierarchy, every live object, the
Objective-C runtime, the heap, `NSUserDefaults`, the app container's files and its
databases, and recorded network traffic including bodies. It can also call arbitrary
selectors.

> [!WARNING]
> Treat an open bridge as a shell inside that app. Anyone who can reach the port can
> read your session tokens and rewrite the app's state.

## Transport model

| Transport | Authentication | Exposure |
|---|---|---|
| **USB** (default) | None | Loopback only. Reaching it needs a cable you already plugged in. |
| **Wi-Fi** | Shared token | Anyone who can route to the device and holds the token. |

The bridge trusts a loopback peer without a token because on iOS, loopback reached
through `usbmuxd` means physical access. It listens on loopback only until you turn
Wi-Fi on deliberately.

`set_token`, the command that enables Wi-Fi access, is itself **refused from
anywhere but loopback**. Wi-Fi access cannot be granted over Wi-Fi.

## Turning it off

Clear the token and go back to USB only:

```
disable_wifi
```

Switch the bridge off entirely, by setting this in the app's environment:

```
FLEX_BRIDGE_DISABLE=1
```

## What is stored, and where

| What | Where | Contains |
|---|---|---|
| Device store | `~/.flexing-mcp/devices.db` on your Mac | Device UDIDs, hardware model, iOS version, and which port block each phone owns |
| Wi-Fi token | The app's own Caches directory on the device | The shared secret `enable_wifi` generated |

Move the device store with `FLEX_MCP_STATE`. Delete it at any time: nothing is lost
but the port pairing. Neither file is ever sent anywhere.

Device UDIDs are identifying. Keep them out of commits, issues and logs; the
repository's `.gitignore` already keeps local config out.

## Rules

- **Never ship an app with this injected.** Not to TestFlight, not to the App Store,
  not to a customer.
- Turn Wi-Fi access off when you finish a session, not "later".
- Do not debug an app signed into an account you would mind losing. A `set_property`
  or `call_method` on live state can corrupt it.
- Use it only on apps and devices you own or are authorised to test.

## Reporting a vulnerability

Open a [security advisory](../../security/advisories/new) rather than a public issue.
Include the iOS version, the device, and the smallest sequence of commands that
reproduces it.

Worth reporting: anything that lets a non-loopback peer act without a token, anything
that makes the bridge answer while the app is backgrounded, or any way to reach one
app's bridge from another app.

## Disclaimer

This software is provided "as is", without warranty of any kind. It is a debugging
tool that modifies a running application's memory; it can crash the app, corrupt its
stored state, or get an account flagged. You accept that risk, and all liability for
how you use it, by using it.
