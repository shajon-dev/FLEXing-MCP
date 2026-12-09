# SPDX-License-Identifier: GPL-3.0-or-later
"""The vocabulary every tool module builds its parameters from.

Each of these carries the wording an agent reads when it decides whether a
parameter is the one it wants, so they live in one place: four of them were
copied between modules in the Node server and had already begun to drift.

Every parameter needs a Field description. Pydantic will happily generate a
schema for a bare `bool = True`, and it comes out undocumented.
"""

from typing import Annotated, Literal

from pydantic import Field

App = Annotated[
    str | int | None,
    Field(
        description=(
            "Which app to act on: a bundle id (or part of one), an app name, a "
            "device UDID, or a port. Omit when only one app has a bridge open. "
            "With the same app on two devices only the port tells them apart. "
            "Prefer a bundle id: a port is not stable, because the app takes the "
            "first free one from 47300 at every launch, so reinstalling or "
            "reopening it can move it. Never reuse a port from an earlier reply; "
            "call list_apps again. A port may be given as a number or a string."
        )
    ),
]

Address = Annotated[
    str | None,
    Field(
        description=(
            "Object address like 0x104e08a00, or an alias: keyWindow, "
            "rootViewController, topViewController, app, userDefaults, bundle, or a "
            "class name."
        )
    ),
]

X = Annotated[float | None, Field(description="Screen x in points.")]
Y = Annotated[float | None, Field(description="Screen y in points.")]


def limit(default: int) -> object:
    """`limit: Annotated[int | None, limit(50)] = None`.

    The number is the bridge's own default, stated so a client can see it. The
    Python default stays None, so an omitted limit is left out of the request
    rather than sent back to the bridge as if it had been asked for.
    """
    return Field(description=f"Maximum results. Default {default}.")


MaxDimension = Annotated[int | None, Field(description="Longest side in pixels. Default 1200.")]
ImageFormat = Annotated[Literal["jpeg", "png"] | None, Field(description="Default jpeg.")]
Quality = Annotated[int | None, Field(description="JPEG quality 10-100. Default 70.")]

IncludeFlex = Annotated[
    bool | None,
    Field(
        description=(
            "Include FLEX's own window. Off by default, so once the explorer is open "
            "on the device its nav bar and table rows don't show up as if they were "
            "the app's."
        )
    ),
]

NameContains = Annotated[
    str | None,
    Field(
        description=(
            "Search the members by name instead of reading a whole class: returns "
            "every property and ivar in the chain whose name contains this, case "
            'ignored. "title" finds currentTitle, titleLabel and _titleView in one '
            "call."
        )
    ),
]

Members = Annotated[
    str | None,
    Field(
        description=(
            'Which classes in the chain to read live values for. "own" (default) is '
            "the element's own class: about thirty values for a UIButton, where the "
            'whole chain is nearly five hundred. "all" for the chain, a class name '
            'for one of them, "none" for counts only. The reply always lists '
            "declaringClasses, so you can see what you have not asked for."
        )
    ),
]

RiskyGetters = Annotated[
    bool | None,
    Field(
        description=(
            "Also call getters added to a class by a category in another binary. Off "
            "by default, because that is where Swift getters live and a failed Swift "
            "precondition traps rather than throwing. The trap is caught and reported "
            "per property, so turning this on costs a leak at worst, not the app. "
            "They are listed either way."
        )
    ),
]

Force = Annotated[
    bool | None,
    Field(
        description=(
            "Read every loaded class even though that killed this app last time. "
            "Realizing a Swift class can abort the process from inside libobjc, where "
            "nothing can catch it, so the app records a walk that never came back and "
            "refuses the next one until this is passed."
        )
    ),
]

Value = Annotated[
    object | None,
    Field(
        description=(
            "The new value. A JSON scalar for numbers, strings and booleans; "
            '{"type":"rect","x":0,"y":0,"width":100,"height":40} for a frame; '
            '{"type":"point"|"size"|"insets",...} for the other named structs; '
            '{"type":"color","r":1,"g":0,"b":0,"a":1} for a colour; {"address":"0x..."} '
            'or {"class":"UIView"} for another object. Any other struct of numbers is '
            "an ordered array of its fields, read against the member's own type: "
            "[1.09,0,0,1.09,0,39] sets a CGAffineTransform, and CATransform3D, "
            "UIOffset, CGVector, NSRange and CMTime work the same way. In a "
            "ComponentKit app a transform is often the only change that survives, "
            "since a frame is put back before your next call."
        )
    ),
]
