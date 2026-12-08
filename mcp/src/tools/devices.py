# SPDX-License-Identifier: GPL-3.0-or-later
"""Finding the device and the apps on it, and choosing a transport.

The only module that reaches past `ask` into the bridge and the config: listing
apps needs no app, and switching transport needs the resolved app's port.
"""

import secrets
from typing import Annotated

from mcp.server import MCPServer
from pydantic import Field

from bridge import call, devices, discover, forget, resolve, scanned
from config import config, set_wifi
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
        result = call(target["port"], "set_token", {"token": token}, force_usb=True)
        set_wifi(host, token)
        forget()
        return text(
            {
                "app": target.get("bundleIdentifier"),
                "port": target["port"],
                "host": host,
                "token": token,
                **result,
                "note": (
                    "Wi-Fi is on for this app only, and only while it stays in the "
                    "foreground. To make it the default for later sessions set "
                    "FLEX_MCP_HOST and FLEX_MCP_TOKEN in this server's environment."
                ),
            }
        )

    @mcp.tool()
    @guarded
    def disable_wifi(app: App = None) -> Reply:
        """Clear an app's Wi-Fi token and go back to USB only. Worth doing when you are finished: an unlocked bridge gives anyone on the network read and write access to that app's memory."""  # noqa: E501
        result = ask(app, "set_token", token="")
        set_wifi(None, None)
        forget()
        return text({**result, "transport": config()["mode"]})
