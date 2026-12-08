# SPDX-License-Identifier: GPL-3.0-or-later
"""The plumbing every tool shares: reach the app, and report failure usefully.

Tool modules import `ask`, `guarded` and `Reply` from here, and parameter types
from `params`. Nothing else.
"""

import functools
import inspect
from collections.abc import Callable
from typing import Any, TypeVar

from mcp.server.mcpserver.exceptions import ToolError
from mcp_types import CallToolResult

from bridge import call, resolve
from errors import BridgeError, TransportError
from format import reset_knobs, set_knobs

#: Every tool's return annotation. The SDK refuses CallToolResult inside a
#: union, so this is the type rather than one option among several, and
#: format.text / format.image are what build it.
Reply = CallToolResult

F = TypeVar("F", bound=Callable)


def ask(
    app: str | int | None,
    cmd: str,
    timeout: float = 15.0,
    force_usb: bool = False,
    extra: dict[str, object] | None = None,
    **args: object,
) -> Any:
    """Resolve the app and send one command.

    Keyword arguments that are None are dropped rather than sent as null: the
    bridge applies its own default for an absent key, and would take an explicit
    null as the answer.

    `extra` carries an argument whose wire name is not a legal Python identifier,
    `class` being the only one. Splatting that in as `**{"class": ...}` works, but
    nothing in the signature says where it lands and a type checker assumes the
    worst.
    """
    target = resolve(app)
    merged = {**args, **(extra or {})}
    present = {key: value for key, value in merged.items() if value is not None}
    try:
        return call(target["port"], cmd, present, timeout=timeout, force_usb=force_usb)
    except TransportError:
        moved = _moved_to(app, target["port"])
        if moved is None:
            raise
        return call(moved, cmd, present, timeout=timeout, force_usb=force_usb)


def _moved_to(app: str | int | None, port: int) -> int | None:
    """Where the app is now, if it is somewhere else.

    An app that is jetsammed mid-call comes back on a different port, which used
    to mean every tool failed until someone ran list_apps by hand. Only a port
    that has actually changed earns a second attempt: the same one failing twice
    is a fault to report, and a command that writes should not be replayed at a
    process that may have run it already.
    """
    from bridge.discovery import forget

    forget()
    try:
        fresh = resolve(app)
    except (BridgeError, TransportError):
        return None
    return fresh["port"] if fresh["port"] != port else None


def guarded(fn: F) -> F:
    """Turn this layer's failures into what the client should see.

    Every expected failure has to leave as a ToolError. The SDK keeps a
    ToolError's message and throws away the message of anything else, so a
    BridgeError raised raw reaches the agent as a bare "Error executing tool X",
    the one thing it cannot act on.

    This is also the only place that knows both the tool's parameters and that
    the tool is running, which is what an oversize reply needs to say how to
    narrow itself.
    """
    knobs = tuple(name for name in inspect.signature(fn).parameters if name != "app")

    @functools.wraps(fn)
    def wrapper(*args: object, **kwargs: object) -> CallToolResult:
        token = set_knobs(knobs)
        try:
            return fn(*args, **kwargs)
        except (BridgeError, TransportError) as exc:
            raise ToolError(exc.message) from exc
        finally:
            reset_knobs(token)

    return wrapper  # type: ignore[return-value]
