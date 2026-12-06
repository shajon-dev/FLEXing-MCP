# SPDX-License-Identifier: GPL-3.0-or-later
"""Turning a bridge reply into what an agent reads.

Both helpers return a CallToolResult, because that is the one return annotation
the SDK accepts for a tool that may answer with an image or with an error of its
own making: it refuses CallToolResult inside a union.

Imports the MCP SDK, so build.py must not import this module: only `bridge/`,
`config` and `errors` are stdlib-only.
"""

import json
from contextvars import ContextVar

from mcp_types import CallToolResult, ImageContent, TextContent

from config import MAX_TEXT

#: Under this, indenting is worth the characters: a reply a person may read.
#: Over it, the indentation is pure cost.
_PRETTY_UNDER = 8_000

#: The parameters of the tool currently running, set by `guarded`. An oversize
#: reply is the one failure whose advice has to be tool-specific: a hint naming
#: `depth` to a tool that only takes `contains` tells an agent to do something
#: impossible, which is worse than saying nothing.
_KNOBS: ContextVar[tuple[str, ...]] = ContextVar("knobs", default=())


def set_knobs(names: tuple[str, ...]) -> object:
    return _KNOBS.set(names)


def reset_knobs(token: object) -> None:
    _KNOBS.reset(token)  # type: ignore[arg-type]


def _too_large_hint() -> str:
    knobs = _KNOBS.get()
    narrow = (
        "Narrow it with this tool's own parameters (" + ", ".join(knobs) + ")"
        if knobs
        else "Narrow the request"
    )
    return narrow + ", or ask find_views for just the elements you care about."


#: json.dumps spaces its separators by default; the Node server did not, and the
#: difference is thousands of characters on a big tree.
_COMPACT = (",", ":")


def _said(body: str, is_error: bool = False) -> CallToolResult:
    return CallToolResult(content=[TextContent(type="text", text=body)], is_error=is_error)


def text(value: object) -> CallToolResult:
    """One text block's worth of reply.

    A string is truncated, because a truncated log is still useful. Structured
    data is not: half a JSON object is worse than a message saying how to ask for
    less, so past the ceiling the payload is dropped and the reply says so. It
    stays parseable JSON either way, which is the whole point of not raising
    here: a ToolError would arrive with the SDK's "Error executing tool" prefix
    in front of it and stop parsing.
    """
    if isinstance(value, str):
        return _said(value[:MAX_TEXT])

    compact = json.dumps(value, separators=_COMPACT, default=str)
    if len(compact) <= _PRETTY_UNDER:
        return _said(json.dumps(value, indent=2, default=str))
    if len(compact) <= MAX_TEXT:
        return _said(compact)

    return _said(
        json.dumps(
            {
                # "bytes" is a character count, as it was in the Node server.
                # Kept under that name so an agent that learned the shape reads it.
                "error": "reply too large",
                "bytes": len(compact),
                "limit": MAX_TEXT,
                "hint": _too_large_hint(),
            },
            separators=_COMPACT,
        ),
        is_error=True,
    )


def image(result: object) -> CallToolResult:
    """A screenshot: the picture, then its metadata as text.

    The base64 is dropped from the text block. It is already the image block, and
    a second copy is tens of thousands of characters of an agent's context spent
    on something it cannot read.
    """
    if not isinstance(result, dict) or not result.get("base64"):
        return text(result)

    meta = {key: value for key, value in result.items() if key != "base64"}
    return CallToolResult(
        content=[
            ImageContent(
                type="image",
                data=result["base64"],
                mime_type="image/" + str(meta.get("format") or "jpeg"),
            ),
            TextContent(type="text", text=json.dumps(meta, separators=_COMPACT, default=str)),
        ]
    )
