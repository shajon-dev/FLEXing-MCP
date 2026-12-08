# SPDX-License-Identifier: GPL-3.0-or-later
"""One command, one short-lived socket.

The wire format is one line of JSON each way: `{"id","cmd","args"}` out,
`{"id","ok","result"|"error"}` back, newline-terminated. The bridge keeps no
session, so there is nothing to reuse a connection for.
"""

import itertools
import json
import socket
from typing import Any

from config import config
from errors import BridgeError, TransportError

_ids = itertools.count(1)

_CHUNK = 65536


def call(
    port: int,
    cmd: str,
    args: dict | None = None,
    timeout: float = 15.0,
    force_usb: bool = False,
) -> Any:
    """Send one command and return its `result`.

    Raises BridgeError when the bridge refuses, TransportError when nothing
    answers. `force_usb` pins the call to loopback through iproxy even in Wi-Fi
    mode, which is what set_token needs: the bridge only accepts it from a
    loopback peer.
    """
    settings = config()
    use_wifi = settings["mode"] == "wifi" and not force_usb

    if not use_wifi:
        # Lazy, so a Wi-Fi-only session never shells out to iproxy at all.
        from bridge.transport import ensure_transport

        ensure_transport()

    payload: dict = {"id": str(next(_ids)), "cmd": cmd, "args": args or {}}
    if use_wifi and settings["token"]:
        payload["token"] = settings["token"]

    address = settings["host"] if use_wifi else "127.0.0.1"
    reply = _send(address, port, payload, timeout)

    if not reply.get("ok"):
        raise BridgeError(
            reply.get("error") or "the bridge refused the command", port=port, cmd=cmd
        )
    return reply.get("result")


def _app_is_gone(port: int, where: str) -> str:
    """A bridge that stops answering has almost always gone with its app, and the
    port it held is the one thing that does not survive a relaunch. Saying
    "closed without replying" sends the reader after a transport fault instead.
    """
    from bridge.discovery import forget

    forget()
    return (
        f"the app on port {port} stopped answering ({where}). It was most likely "
        "relaunched or reinstalled, which moves its port. Call list_apps to get "
        "the current one; the scan cache has been dropped already"
    )


def _nothing_listening(port: int, where: str, exc: OSError) -> str:
    """iproxy accepts a connection before it asks the device, so a device port
    with nothing behind it arrives here as a reset rather than a refusal. That is
    the most misread error in this system: it looks like a network fault and it
    means the app is gone.
    """
    from bridge.discovery import forget

    forget()
    return (
        f"{where}: {exc}. The forward was there but nothing on the device was listening, "
        f"so whatever held port {port} has been killed, jetsammed or relaunched onto "
        "another port. Pass app=<bundle id> instead of a port and the device's directory "
        "will find it; the scan cache has been dropped already"
    )


def _send(address: str, port: int, payload: dict, timeout: float) -> dict:
    where = f"{address}:{port}"
    line = (json.dumps(payload) + "\n").encode()
    try:
        with socket.create_connection((address, port), timeout=timeout) as sock:
            sock.settimeout(timeout)
            sock.sendall(line)
            buffer = bytearray()
            while b"\n" not in buffer:
                piece = sock.recv(_CHUNK)
                if not piece:
                    raise TransportError(_app_is_gone(port, where))
                buffer += piece
    except TimeoutError as exc:
        raise TransportError(
            f"timed out after {timeout}s talking to {where}", timed_out=True
        ) from exc
    except (ConnectionResetError, BrokenPipeError) as exc:
        raise TransportError(_nothing_listening(port, where, exc)) from exc
    except OSError as exc:
        raise TransportError(f"{where}: {exc}") from exc

    head = bytes(buffer).split(b"\n", 1)[0]
    try:
        reply = json.loads(head)
    except ValueError as exc:
        raise TransportError(f"unparseable reply from {where}: {exc}") from exc
    if not isinstance(reply, dict):
        raise TransportError(f"{where} replied with {type(reply).__name__}, not an object")
    return reply
