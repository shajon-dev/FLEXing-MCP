# SPDX-License-Identifier: GPL-3.0-or-later
"""Changing the running app: read a value, write a value, call a method, fire
a control's actions.
"""

from typing import Annotated, Literal

from mcp.server import MCPServer
from pydantic import Field

from format import text
from params import Address, App, Value, X, Y
from tools._base import Reply, ask, guarded


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def get_property(
        name: Annotated[str, Field(description="Property, ivar, or dotted key path.")],
        address: Address = None,
        app: App = None,
    ) -> Reply:
        """Read one property, ivar or dotted key path off an object, falling back to the ivar when KVC refuses the name. element_details already returns every property, so use this when you want one value cheaply, or when you need to walk a chain the tree does not show: "rootViewController.view.subviews", "delegate.session.configuration"."""  # noqa: E501
        return text(ask(app, "get", address=address, name=name))

    @mcp.tool()
    @guarded
    def set_property(
        name: Annotated[str, Field(description="Property or ivar name.")],
        address: Address = None,
        value: Value = None,
        kind: Annotated[
            Literal["property", "ivar"] | None,
            Field(description="Force one. Default: property first, then ivar."),
        ] = None,
        app: App = None,
    ) -> Reply:
        """Write a property or ivar on a live object; the UI changes immediately. Good for proving a theory in seconds: set a frame, flip isHidden, change a colour, put a view's alpha back to 1 to find out whether it was ever laid out correctly."""  # noqa: E501
        return text(ask(app, "set", address=address, name=name, value=value, kind=kind))

    @mcp.tool()
    @guarded
    def call_method(
        selector: Annotated[str, Field(description="e.g. setNeedsLayout, or setAlpha:")],
        address: Address = None,
        args: Annotated[
            list | None,
            Field(
                description=(
                    "One entry per colon in the selector. Same value shapes as "
                    'set_property: JSON scalars, {"address":"0x..."}, {"class":"UIView"}, '
                    '{"type":"rect",...}, and an ordered array of numbers for any other '
                    "struct, laid out against the argument's own encoding: "
                    "[[1.09,0,0,1.09,0,39]] for setTransform:."
                )
            ),
        ] = None,
        app: App = None,
    ) -> Reply:
        """Invoke any selector on a live object or class and get the return value back, with arguments coerced to the selector's own types. Use it to run the app's own code: layoutIfNeeded, reloadData, a view controller's private refresh method, a singleton's accessor. Runs on the main thread, like a tap would."""  # noqa: E501
        return text(ask(app, "call", timeout=30.0, address=address, selector=selector, args=args))

    @mcp.tool()
    @guarded
    def tap(
        address: Address = None,
        x: X = None,
        y: Y = None,
        all: Annotated[
            bool | None,
            Field(
                description=(
                    "Fire every candidate, not just the best one. Includes long "
                    "presses and double taps, so on a signed-in account this can "
                    "navigate somewhere you did not ask for. Default false."
                )
            ),
        ] = None,
        dry_run: Annotated[
            bool | None,
            Field(description="Fire nothing and return what a real call would. Default false."),
        ] = None,
        app: App = None,
    ) -> Reply:
        """Fire a view's own action, by address or at a screen point. One action by default: a UIControl's, else a single-tap recognizer, never a long press. The reply's `candidates` lists everything that could have fired, best first; pass all=true to fire them all, or dry_run=true to see them without firing. This is NOT a real touch: nothing goes through the touch system, so highlight states, hit-testing and anything reading UIEvent are bypassed. It also carries no touch location, which matters when one recognizer is shared between siblings -- a tab bar, a row of items -- because the handler works out what was tapped from the last real touch and quietly acts on the wrong element while the reply looks right. The reply reports that point as `recognizers[].lastTouchInWindow` and warns when the action came from an ancestor; `x`/`y` go through the same firing path, so they are not a way round it. Where it matters, call the app's own method with call_method instead. For genuine input, drive the app with a WebDriverAgent-based tool and use this server to inspect what happened."""  # noqa: E501
        return text(ask(app, "tap", address=address, x=x, y=y, all=all, dry_run=dry_run))

    @mcp.tool()
    @guarded
    def watch_property(
        name: Annotated[
            str,
            Field(description="The property to watch, e.g. hidden, alpha, frame."),
        ],
        action: Annotated[
            Literal["start", "read", "stop", "list"] | None,
            Field(description="Default start."),
        ] = None,
        address: Address = None,
        limit: Annotated[
            int | None, Field(description="Changes to return on read. Default 50.")
        ] = None,
        app: App = None,
    ) -> Reply:
        """Watch one property on one live object and find out what keeps changing it. `start`, reproduce the behaviour, then `read`: each change comes back with its old and new value and the symbolicated stack of whoever set it, which is the half of "what moved this" nothing else here answers. Use it when a view you hid comes back, or a frame is overwritten after layout. `stop` when done, because the object is held alive until you do. Two real limits: a write that bypasses the setter, such as a direct ivar store, does not notify; and a property the class does not make observable is refused rather than silently recording nothing."""  # noqa: E501
        return text(ask(app, "watch", action=action, name=name, address=address, limit=limit))
