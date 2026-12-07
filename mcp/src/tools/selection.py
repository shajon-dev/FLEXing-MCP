# SPDX-License-Identifier: GPL-3.0-or-later
"""Selection, and the one big dump that goes with it.

select_element is the centre of this server: it drives FLEX's own selection path
on the device, so the phone visibly shows what the agent picked, and it answers
the whole question in one reply instead of making the agent chain four tools
together.
"""

from typing import Annotated

from mcp.server import MCPServer
from pydantic import Field

from format import text
from params import Address, App, Members, NameContains, RiskyGetters, X, Y
from tools._base import Reply, ask, guarded

SLOW = 30.0


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def select_element(
        address: Address = None,
        x: X = None,
        y: Y = None,
        details: Annotated[
            bool, Field(description="Include the full element dump. Default true.")
        ] = True,
        methods: Annotated[
            bool | None, Field(description="Add the method list to the dump. Default false.")
        ] = None,
        name_contains: NameContains = None,
        members: Members = None,
        risky_getters: RiskyGetters = None,
        app: App = None,
    ) -> Reply:
        """Select an element in FLEX, by address or at a screen point, and get everything about it back in one reply.

        On the device this goes through FLEX's own selection path, so the phone shows exactly what someone tapping would see: the coloured overlay on the element, the outlined stack of every view under that point, and the element's description in the FLEX toolbar.

        The reply carries the selected element, `selectedIndexInStack`, `stackAtPoint` (the same list FLEX's hierarchy tree shows, deepest last) and, unless you pass details=false, the element's own details: its class chain, its own class's properties and ivars with live values, geometry, layer, superview and view-controller chains, accessibility, Auto Layout, gesture recognizers, the responder chain, and for a control its state and the target/action pairs a tap would really run.

        It deliberately stops there rather than reading every inherited property, which runs to hundreds. From here: `view_hierarchy` with this address for the tree around it, `element_details` with members=<class> or members=all for the rest.

        Nothing is opened on the device and nothing has to be dismissed: the phone simply draws the element, captioned, the instant this returns.
        """  # noqa: E501
        return text(
            ask(
                app,
                "select",
                timeout=SLOW,
                address=address,
                x=x,
                y=y,
                details=details,
                methods=methods,
                name_contains=name_contains,
                members=members,
                risky_getters=risky_getters,
            )
        )

    @mcp.tool()
    @guarded
    def current_selection(app: App = None) -> Reply:
        """What FLEX has selected on the device right now, the toolbar text it is showing, and the stack of views at the last selection point. Use it to confirm the device agrees with what you think you selected, or to pick up a selection a human made by hand."""  # noqa: E501
        return text(ask(app, "selection"))

    @mcp.tool()
    @guarded
    def element_details(
        address: Address = None,
        methods: Annotated[
            bool | None, Field(description="Include the method list. Default false.")
        ] = None,
        values: Annotated[
            bool | None, Field(description="Read property and ivar values. Default true.")
        ] = None,
        use_view: Annotated[
            bool | None,
            Field(description="Given a view controller, describe its view instead. Default false."),
        ] = None,
        name_contains: NameContains = None,
        members: Members = None,
        info_page: Annotated[
            bool | None,
            Field(
                description=(
                    "Also open FLEX's ⓘ page for this element on the device, the one the "
                    "tree's info button leads to, and answer with the rows it is listing: "
                    "which differ from one kind of object to the next. Default true. Set "
                    "false to read without changing what the phone shows."
                )
            ),
        ] = None,
        info_rows: Annotated[
            int | None, Field(description="How many of that page's rows to return. Default 60.")
        ] = None,
        risky_getters: RiskyGetters = None,
        app: App = None,
        sections: Annotated[
            str | None,
            Field(
                description=(
                    "Comma-separated sections to return, instead of all of them: "
                    "geometry, flags, hierarchy, autoLayout, accessibility, layer, "
                    "control, gestureRecognizers, responderChain, members. The "
                    "address, class and description always come back. Use it to "
                    "make this usable in a loop: the full reply runs past a "
                    "hundred lines for a plain container, most of it autoLayout."
                )
            ),
        ] = None,
    ) -> Reply:
        """Everything FLEX's ⓘ button shows for one element, for any address: it opens that very page on the device and answers with both its own reading and the rows that page is listing: geometry, layer, flags, accessibility, Auto Layout, gestures, the view-controller and responder chains, and live property and ivar values.

        By default it reads only the element's own class, because the whole chain is hundreds of values and most of them belong to UIView rather than to this element. `declaringClasses` in the reply tells you what each class in the chain holds; ask for one with members=<class name>, or members=all when you really want it. Works on plain objects too: a view model, a singleton, anything with an address.
        """  # noqa: E501
        return text(
            ask(
                app,
                "details",
                timeout=SLOW,
                address=address,
                methods=methods,
                values=values,
                use_view=use_view,
                name_contains=name_contains,
                members=members,
                info_page=info_page,
                info_rows=info_rows,
                risky_getters=risky_getters,
                sections=sections,
            )
        )

    @mcp.tool()
    @guarded
    def why_not_visible(address: Address = None, app: App = None) -> Reply:
        """Why an element is not on screen, answered in one call. Walks up from it and names the first ancestor that hides it: `hidden`, alpha 0, a zero size, or never reaching a window. When nothing in the chain hides it, hit-tests its centre and reports whatever is sitting on top instead. The reply carries the whole chain with each step's hidden, alpha, size and clipsToBounds, so "it should be there and is not" stops being a guessing game."""  # noqa: E501
        return text(ask(app, "visibility", address=address))
