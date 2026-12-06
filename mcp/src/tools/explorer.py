# SPDX-License-Identifier: GPL-3.0-or-later
"""The device's screen.

The phone is an output here, not an input: every command draws its result on it
automatically, and there is nothing on screen to tap, nothing to dismiss. These
two tools are only for turning that off and for FLEX's own tweak UI, which is
driven by command here too: the tree included.
"""

from typing import Annotated, Literal

from mcp.server import MCPServer
from pydantic import Field

# flex_explorer takes a parameter called `text`, which would shadow the formatter.
from format import text as as_text
from params import Address, App
from tools._base import Reply, ask, guarded


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def preview(
        action: Annotated[
            Literal["show", "clear"] | None,
            Field(description="Default show, which needs an address."),
        ] = None,
        address: Address = None,
        app: App = None,
    ) -> Reply:
        """Put an element on the device's preview without reading anything about it, or clear the preview.

        You rarely need this: every tool that lands on a view already outlines it on the phone and captions it with the command that found it, so whoever is holding the device sees what you are looking at as you look at it. Reach for this to point at something, or with action=clear to leave the screen as you found it.

        The preview is a window of its own that takes no touches, so it can never intercept a tap, and it is left out of every hierarchy walk.
        """  # noqa: E501
        if action == "clear":
            return as_text(ask(app, "deselect"))
        return as_text(ask(app, "highlight", action=action, address=address))

    @mcp.tool()
    @guarded
    def flex_explorer(
        action: Annotated[
            Literal["tree", "filter", "close", "show", "hide", "toggle"],
            Field(
                description=(
                    "tree opens the hierarchy tree, filter searches inside it, close "
                    "dismisses it. show/hide/toggle are the floating toolbar alone. "
                    "Default toggle."
                )
            ),
        ] = "toggle",
        text: Annotated[
            str | None,
            Field(
                description=(
                    "For filter: what to type into the tree's filter bar. Empty clears it."
                )
            ),
        ] = None,
        limit: Annotated[
            int | None,
            Field(description="Rows to return from the open screen. Default 40."),
        ] = None,
        app: App = None,
    ) -> Reply:
        """FLEX's own on-device UI, the floating toolbar, and the view hierarchy tree it opens, driven from here instead of by tapping the phone.

        `tree` opens the hierarchy tree on the device at whatever `select_element` last selected, the same screen the toolbar's views button gives, and answers with the rows it is showing. `filter` types into that screen's filter bar and answers with what survives, so the tree's own search is yours as well. `close` puts it away.

        You need none of this to read a view: `select_element`, `view_hierarchy` and `find_views` return more than the tree shows and leave the app's own screen visible. Open the tree when a person is holding the device and should see it, or to search FLEX's own list.
        """  # noqa: E501
        return as_text(ask(app, "explorer", action=action, text=text, limit=limit))
