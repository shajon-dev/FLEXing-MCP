# SPDX-License-Identifier: GPL-3.0-or-later
"""Seeing the screen: the view tree, the controller tree, a picture, and the
accessibility tree. One tool each: an agent orienting itself in an unknown app
asks exactly these four questions.
"""

from typing import Annotated

from mcp.server import MCPServer
from pydantic import Field

from format import image, text
from params import Address, App, ImageFormat, IncludeFlex, MaxDimension, Quality
from tools._base import Reply, ask, guarded

SLOW = 30.0


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def view_hierarchy(
        address: Address = None,
        depth: Annotated[int | None, Field(description="How deep to walk. Default 40.")] = None,
        ancestors: Annotated[
            bool | None,
            Field(
                description=(
                    "With an address, also return the chain of views above it, "
                    "outermost first, so you can see where the element sits without "
                    "pulling the whole window. Each step says whether ComponentKit "
                    "mounts it and which component subtree the element is inside of. "
                    "Default true."
                )
            ),
        ] = None,
        max_nodes: Annotated[int | None, Field(description="Node budget. Default 2000.")] = None,
        include_hidden: Annotated[
            bool | None, Field(description="Include hidden views. Default false.")
        ] = None,
        include_text: Annotated[
            bool | None, Field(description="Include view text. Default true.")
        ] = None,
        include_flex: IncludeFlex = None,
        app: App = None,
    ) -> Reply:
        """The live UIView tree: class names, frames in both view and window coordinates, text, accessibility labels, visibility, and the view controller that owns each node. Every node carries an `address` the other tools take.

        Pass `address` to work on one element's neighbourhood instead of every window: you get that element's subtree plus the chain of views above it. That is the step after select_element, the tree as FLEX shows it from that position, and it keeps a big app's thousands of views out of the reply.

        A ComponentKit node names the component mounted in it. Where that cannot be read the node says so in `componentView` rather than guessing: `componentOwner` is only ever a component class, never the view's own.

        Walking a tree reads live views, and on a Swift-heavy app that is not free of risk: a reply that stops arriving means the app went, and reporting it is all the bridge can do. Keep `depth` and the subtree small on an app you cannot afford to lose.
        """  # noqa: E501
        return text(
            ask(
                app,
                "hierarchy",
                timeout=SLOW,
                address=address,
                depth=depth,
                ancestors=ancestors,
                max_nodes=max_nodes,
                include_hidden=include_hidden,
                include_text=include_text,
                include_flex=include_flex,
            )
        )

    @mcp.tool()
    @guarded
    def view_controllers(
        depth: Annotated[int | None, Field(description="Default 20.")] = None,
        app: App = None,
    ) -> Reply:
        """The UIViewController tree per window, presented and child controllers, and which one is on top. The quickest way to tell what screen the app is actually on."""  # noqa: E501
        return text(ask(app, "view_controllers", depth=depth))

    @mcp.tool()
    @guarded
    def screenshot(
        address: Address = None,
        max_dimension: MaxDimension = None,
        format: ImageFormat = None,
        quality: Quality = None,
        app: App = None,
    ) -> Reply:
        """A picture of the whole screen, or of one view, layer or controller by address. This is an in-app render, not a framebuffer grab: Metal and OpenGL layers, video, DRM content, secure text fields, the keyboard and the status bar come back blank. A render that comes back as one flat colour sets `blank: true` rather than looking like an empty screen, which is what a screenshot taken too soon after a relaunch produces. Anything in frame that could not be drawn is listed in `blankRegions` with its rect, so a hole in the picture can be told from nothing being there: judge those areas by geometry, or have someone look at the screen."""  # noqa: E501
        return image(
            ask(
                app,
                "screenshot",
                timeout=SLOW,
                address=address,
                max_dimension=max_dimension,
                format=format,
                quality=quality,
            )
        )

    @mcp.tool()
    @guarded
    def accessibility_tree(
        address: Address = None,
        contains: Annotated[
            str | None,
            Field(
                description=(
                    "Search instead of walking: return a flat list of the elements "
                    "whose label, value, identifier or class contains this, case "
                    "ignored. Far cheaper than the whole tree when you are looking "
                    "for one thing."
                )
            ),
        ] = None,
        depth: Annotated[int | None, Field(description="Default 40.")] = None,
        max_nodes: Annotated[int | None, Field(description="Default 1500.")] = None,
        app: App = None,
    ) -> Reply:
        """The accessibility tree: labels, values, hints, identifiers, traits and frames, including synthetic elements that have no view of their own. Use it to audit VoiceOver, or to find an element a UI test would address by identifier. Pass `contains` to search it rather than read all of it."""  # noqa: E501
        return text(
            ask(
                app,
                "accessibility",
                timeout=SLOW,
                address=address,
                contains=contains,
                depth=depth,
                max_nodes=max_nodes,
            )
        )
