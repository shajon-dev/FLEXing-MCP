# SPDX-License-Identifier: GPL-3.0-or-later
"""The ObjC runtime and the heap: reaching objects the view tree cannot see."""

from typing import Annotated

from mcp.server import MCPServer
from pydantic import Field

from errors import BridgeError
from format import text
from params import Address, App, Force, limit
from tools._base import Reply, ask, guarded


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def inspect_class(
        name: Annotated[
            str,
            Field(
                description=(
                    "A class name. Exact: the full class report. Partial or lower-case: "
                    "the matching class list."
                )
            ),
        ],
        limit: Annotated[int | None, limit(200)] = None,
        force: Force = None,
        app: App = None,
    ) -> Reply:
        """Look at a class. Given an exact class name you get the whole picture: methods, properties, ivars, protocols, superclass chain, instance size and the image it came from. Given a partial name you get every loaded class that matches, so you can find the right one first. One call either way. An exact name is also the safer one: matching a partial name has to read every loaded class, which can abort an app with Swift classes that cannot be realized. Safer, not safe: reading one class reaches its methods, properties and ivars, and an app has been seen to die on an exact name too, so on a Swift-heavy app expect this to be able to kill it."""  # noqa: E501
        # Only a refusal means the name is not an exact class; a TransportError
        # means nothing answered, and must not be reported as a failed match.
        try:
            info = ask(app, "class_info", timeout=30.0, name=name, limit=limit)
        except BridgeError:
            info = None
        if info:
            return text(info)

        matches = ask(app, "classes", timeout=30.0, query=name, limit=limit, force=force)
        return text(
            {
                **matches,
                "note": f'No class is named exactly "{name}"; these matched. Call again with one.',
            }
        )

    @mcp.tool()
    @guarded
    def find_instances(
        # validation_alias, not alias: the SDK calls the tool with each field's
        # `alias` where one is set, and `class=` is a syntax error in Python.
        klass: Annotated[str, Field(validation_alias="class", description="Exact class name.")],
        call: Annotated[
            str | None,
            Field(
                description=(
                    "A no-argument selector to send to every instance, with the "
                    "value returned beside each one. Turns one question about "
                    "twenty instances into one call instead of twenty."
                )
            ),
        ] = None,
        limit: Annotated[int | None, limit(50)] = None,
        force: Force = None,
        app: App = None,
    ) -> Reply:
        """Every live instance of a class, found by walking the heap: the way to get an address for a model object, a singleton or a cache that nothing in the view tree points at. Only sees the malloc zones FLEX walks, so a system or out-of-process class can come back empty even though it exists. Reads every loaded class on the way, which makes iOS realize them all: a Swift class that cannot be realized aborts the app from inside libobjc, so after one of those the bridge refuses the next walk until force=true."""  # noqa: E501
        return text(
            ask(
                app,
                "instances",
                timeout=60.0,
                limit=limit,
                call=call,
                force=force,
                extra={"class": klass},
            )
        )

    @mcp.tool()
    @guarded
    def find_references(
        address: Annotated[
            str,
            Field(
                description=(
                    "Object address like 0x104e08a00, or an alias: keyWindow, "
                    "rootViewController, topViewController, app, userDefaults, bundle, or a "
                    "class name."
                )
            ),
        ],
        limit: Annotated[int | None, limit(50)] = None,
        force: Force = None,
        app: App = None,
    ) -> Reply:
        """Which live objects hold a reference to this one, and through which ivar. For chasing a retain cycle, or answering 'who owns this view controller and why is it still alive'. Reads every loaded class on the way, with the same risk and the same force=true escape as find_instances."""  # noqa: E501
        return text(ask(app, "references", timeout=60.0, address=address, limit=limit, force=force))

    @mcp.tool()
    @guarded
    def heap_summary(
        limit: Annotated[int | None, limit(50)] = None,
        force: Force = None,
        app: App = None,
    ) -> Reply:
        """Instance counts and approximate bytes per class across the heap, biggest first. Take one before and one after the suspect flow: a class whose count only goes up is your leak. Reads every loaded class on the way, with the same risk and the same force=true escape as find_instances."""  # noqa: E501
        return text(ask(app, "heap_summary", timeout=60.0, limit=limit, force=force))

    @mcp.tool()
    @guarded
    def probe_keys(
        names: Annotated[
            list[str],
            Field(description="The keys to try, e.g. ['__typename', 'items', 'content']."),
        ],
        address: Address = None,
        app: App = None,
    ) -> Reply:
        """Try a list of keys on one object and find out which ones it answers. For a model that declares no properties and no methods, which is what generated GraphQL types look like, guessing a key is the only way in, and guessing one per call is six calls to learn nothing. This reports `answered` with each value and `refused` with the reason, in one call. Reach for inspect_class or element_details first when the class does declare its members."""  # noqa: E501
        return text(ask(app, "probe", names=names, address=address))
