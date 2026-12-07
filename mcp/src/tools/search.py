# SPDX-License-Identifier: GPL-3.0-or-later
"""Finding an element when you do not have its address yet."""

from typing import Annotated

from mcp.server import MCPServer
from pydantic import Field

# `text` is also the name of one of find_views' parameters.
from format import text as as_text
from params import App, IncludeFlex, limit
from tools._base import Reply, ask, guarded


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def find_views(
        query: Annotated[
            str | None,
            Field(
                description=(
                    "One string, matched against the class name, the element's text, its "
                    "accessibility label and its identifier: a match on any of them counts. "
                    "This is the search box: reach for it first, and narrow with the named "
                    "fields below when you need to."
                )
            ),
        ] = None,
        # validation_alias, not alias: the SDK calls the tool with each field's
        # `alias` where one is set, and `class=` is not a legal parameter name.
        klass: Annotated[
            str | None,
            Field(
                validation_alias="class",
                description="Case-insensitive substring of the class name.",
            ),
        ] = None,
        text: Annotated[
            str | None,
            Field(
                description=(
                    "Case-insensitive substring of the element's text: a label's text, a "
                    "button's title, a field's text or placeholder."
                )
            ),
        ] = None,
        accessibilityLabel: Annotated[
            str | None, Field(description="Case-insensitive substring.")
        ] = None,
        accessibilityIdentifier: Annotated[str | None, Field(description="Exact match.")] = None,
        under: Annotated[
            str | None,
            Field(
                description=(
                    "Search only this element's subtree, by address. The way to ask "
                    "what a cell or a container holds without walking the tree."
                )
            ),
        ] = None,
        exact: Annotated[
            bool | None,
            Field(
                description=(
                    "Require the whole value to equal what you asked for, instead "
                    'of containing it. Without it, label "Reels" also matches '
                    '"#funnyreels". Default false.'
                )
            ),
        ] = None,
        visible_only: Annotated[
            bool | None,
            Field(
                description=(
                    "Keep only what is actually on screen. Walks the ancestors too, "
                    "so a label inside a hidden container is excluded. Default true."
                )
            ),
        ] = None,
        include_flex: IncludeFlex = None,
        limit: Annotated[int | None, limit(50)] = None,
        app: App = None,
    ) -> Reply:
        """Search the live view tree and get addresses plus window-coordinate frames back, with every match outlined on the phone as you search. The usual first step: find the button by its title, then select_element on its address.

        `query` is the loose one: one string against class, text, label and identifier at once. The named fields are ANDed with each other and with `query`, for when you need to be exact. `under` narrows the search to one subtree, and every match carries its `depth` below the root it was found from. `count` is how many came back and `total` how many exist, so a `truncated` reply does not read as a complete answer.
        """  # noqa: E501
        return as_text(
            ask(
                app,
                "find_views",
                timeout=30.0,
                query=query,
                text=text,
                accessibilityLabel=accessibilityLabel,
                accessibilityIdentifier=accessibilityIdentifier,
                under=under,
                exact=exact,
                visible_only=visible_only,
                include_flex=include_flex,
                limit=limit,
                extra={"class": klass},
            )
        )

    @mcp.tool()
    @guarded
    def hit_test(
        x: Annotated[float, Field(description="Screen x in points.")],
        y: Annotated[float, Field(description="Screen y in points.")],
        app: App = None,
    ) -> Reply:
        """Which view a touch at a screen point would actually reach, per window, with the full superview chain above it. The tool for 'why does this tap go to the wrong view': an overlay with no background colour, a gesture recognizer swallowing the touch, or a frame that is not where it looks."""  # noqa: E501
        return as_text(ask(app, "hit_test", x=x, y=y))
