# SPDX-License-Identifier: GPL-3.0-or-later
"""Finding the device and the apps on it, and choosing a transport.

The only module that reaches past `ask` into the bridge and the config: listing
apps needs no app, and switching transport needs the resolved app's port.
"""

import secrets
from typing import Annotated, Literal

from mcp.server import MCPServer
from pydantic import Field

from bridge import call, devices, discover, forget, resolve, scanned
from config import config, port_range, set_wifi, use_wifi
from errors import BridgeError, TransportError
from format import text
from params import App
from tools._base import Reply, ask, guarded


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def list_apps(
        rescan: Annotated[
            bool | None,
            Field(
                description=(
                    "Ignore the 3s cache. Use after relaunching or reinstalling an "
                    "app, either of which can change its port."
                )
            ),
        ] = None,
    ) -> Reply:
        """List every app with a FLEX bridge open, across all attached devices, with bundle id, port, UDID, hardware model and iOS version. Start here: every other tool's `app` argument takes one of these, and may be omitted when only one app is listed. Each device gets its own block of 16 ports, so the same app on two phones appears twice, once per port. Prefer `app=<bundle id>` or `bundle@udid` to a port: a port belongs to a launch, not to an app, and the first port of each block is a directory hosted by SpringBoard that knows where every app is now, so a bundle id keeps working across a relaunch, a crash or a jetsam while a port does not."""  # noqa: E501
        if rescan:
            forget()
        apps = discover(fresh=True)
        reply = {
            "transport": config()["mode"],
            "scannedPorts": scanned(),
            "devices": devices(),
            "apps": apps,
        }
        if not apps:
            reply["hint"] = (
                "Bring the app to the foreground: iOS suspends background apps, which "
                "closes the bridge socket."
            )
        return text(reply)

    @mcp.tool()
    @guarded
    def app_info(app: App = None) -> Reply:
        """Everything about the app and device in one call: bundle id, process id, device model, iOS version, screen size and scale, window count, and the bridge commands this build supports."""  # noqa: E501
        return text(ask(app, "info"))

    @mcp.tool()
    @guarded
    def transport(
        mode: Annotated[
            Literal["usb", "wifi"] | None,
            Field(description="Omit to report the current state and change nothing."),
        ] = None,
        host: Annotated[
            str | None,
            Field(description="The phone's LAN address, for mode=wifi. Kept if omitted."),
        ] = None,
        token: Annotated[
            str | None,
            Field(
                description=(
                    "The token enable_wifi reported earlier, for mode=wifi. Kept if omitted."
                )
            ),
        ] = None,
    ) -> Reply:
        """Report or switch how this server reaches the phone, without sending anything to the device: this works with the cable out and with the phone asleep. Use it to turn Wi-Fi back on when that phone already has a token (enable_wifi needs USB, so it is no help once the cable is gone), to get back to USB when Wi-Fi has stopped answering, and to read the transport, the host and whether a token is held instead of inferring them from an error."""  # noqa: E501
        if mode == "wifi":
            held = config()
            host, token = host or held["host"], token or held["token"]
            if not host:
                raise BridgeError(
                    "mode=wifi needs host=<the phone's LAN address>, and token= unless one "
                    "is already held. This tool only chooses which way to send; setting a "
                    "token on the phone is enable_wifi, over USB"
                )
            set_wifi(host, token)
            forget()
        elif mode == "usb":
            use_wifi(False)  # the host and token are kept, so wifi can come back
            forget()

        now = config()
        return text(
            {
                "transport": now["mode"],
                "host": now["host"],
                "tokenHeld": bool(now["token"]),
                "pinnedUdid": now["udid"],
                "devicePorts": port_range(),
                "note": (
                    "Nothing was sent to the phone, so this is what this server will do, "
                    "not what the phone will accept. list_apps says which. Over Wi-Fi an "
                    "app answers only while it is in the foreground: iOS suspends a "
                    "background app and takes its socket with it."
                ),
            }
        )

    @mcp.tool()
    @guarded
    def enable_wifi(
        host: Annotated[str, Field(description="The phone's LAN address, e.g. 192.168.1.42.")],
        token: Annotated[
            str | None, Field(description="A shared secret. Generated if omitted.")
        ] = None,
        app: App = None,
    ) -> Reply:
        """Set the token that unlocks Wi-Fi access for an app and switch this server to it. Runs over USB, because the bridge only accepts set_token from a loopback peer. After this the Mac and phone only need to share a network."""  # noqa: E501
        target = resolve(app)
        token = token or secrets.token_urlsafe(24)
        use_wifi(False)  # the loop below has to go over USB to be trusted
        unlocked, refused = _share_token(target, token, force_usb=True)
        if not unlocked:
            raise BridgeError(
                f"no bridge accepted the token: {'; '.join(refused) or 'nothing answered'}"
            )
        set_wifi(host, token)
        forget()
        return text(
            {
                "host": host,
                "token": token,
                "unlocked": unlocked,
                **({"refused": refused} if refused else {}),
                "note": (
                    "Every bridge on that device now takes this token, the directory "
                    "included, so Wi-Fi reaches whatever is in the foreground rather "
                    "than one app. An app launched later binds its port with no token "
                    "and needs enable_wifi again over USB. To make this the default "
                    "for later sessions set FLEX_MCP_HOST and FLEX_MCP_TOKEN in this "
                    "server's environment."
                ),
            }
        )

    def _share_token(target: dict, token: str, force_usb: bool) -> tuple[list[str], list[str]]:
        """Set one token on every bridge on the target's device.

        A token is per app, because it lives in that app's own Caches directory.
        Unlocking one app and switching the server to Wi-Fi therefore used to
        hide every other bridge on the phone, the directory among them: they do
        not refuse visibly, they drop out of the scan, which reads as Wi-Fi
        simply not working.
        """
        here = target.get("udid")
        peers = [app for app in discover() if app.get("udid") == here] or [target]
        unlocked: list[str] = []
        refused: list[str] = []
        for peer in peers:
            name = peer.get("bundleIdentifier") or str(peer["port"])
            try:
                # 5s, not the default 15: over Wi-Fi a phone that has gone away
                # holds every one of these to the deadline, and a phone has ten apps.
                call(peer["port"], "set_token", {"token": token}, 5.0, force_usb)
                unlocked.append(name)
            except (BridgeError, TransportError) as exc:
                refused.append(f"{name}: {exc.message}")
        return unlocked, refused

    @mcp.tool()
    @guarded
    def disable_wifi(app: App = None) -> Reply:
        """Clear an app's Wi-Fi token and go back to USB only. Worth doing when you are finished: an unlocked bridge gives anyone on the network read and write access to that app's memory. This server ends up on USB whether or not the phone could be reached, so a phone that has gone quiet never leaves the transport half-switched."""  # noqa: E501
        try:
            locked, refused = _share_token(resolve(app), "", force_usb=False)
        except (BridgeError, TransportError) as exc:
            raise BridgeError(
                f"could not clear the token: {exc.message}. This server is back on USB "
                "either way, but the phone still accepts that token: the bridge keeps it "
                "in the app's Caches directory, so it outlives a relaunch. Run this again "
                "with the app in the foreground"
            ) from exc
        finally:
            set_wifi(None, None)
            forget()
        return text(
            {
                "locked": locked,
                **({"refused": refused} if refused else {}),
                "transport": config()["mode"],
            }
        )
