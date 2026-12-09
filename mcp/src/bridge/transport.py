# SPDX-License-Identifier: GPL-3.0-or-later
"""iproxy, which forwards the Mac's loopback to each device's.

usbmuxd is what makes the USB path work: the bridge trusts a loopback peer
without a token, and iproxy is how a connection from this machine arrives as
one. In Wi-Fi mode none of this runs.

Two phones can be plugged in at once, and both bind the same ports inside their
own apps, so each device gets its own block of Mac ports: device *n* answers on
`PORT_FIRST + n * PORT_COUNT` upwards. `ensure_transport` hands back that
mapping and the port scan walks every block.
"""

import atexit
import shutil
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path

import store
from config import PORT_COUNT, PORT_FIRST, PORTS, config
from errors import TransportError

_lock = threading.Lock()

#: udid -> (iproxy, the local port its block starts at, whether it was started
#: in network mode). The key is "" for the unpinned single-device case, where
#: iproxy chooses the device itself.
_children: dict[str, tuple[subprocess.Popen, int, bool]] = {}
_slots: list[dict] = []

#: Devices whose block another process already forwards, so we never started a
#: child for them and must not keep trying to.
_borrowed: dict[str, int] = {}

#: How long to wait for iproxy to have its listeners up, and how often to look.
_READY_TIMEOUT = 3.0
_READY_STEP = 0.05


def ensure_transport(rescan: bool = False) -> list[dict]:
    """Make sure every attached device has a forward, and say where each is.

    Each slot is `{"udid", "first", "error"}`: `first` is the local port that
    maps to the device's `PORT_FIRST`. Safe to call from several threads: the
    port scan probes every block at once.
    """
    if config()["mode"] == "wifi":
        return [{"udid": None, "first": PORT_FIRST, "error": None}]
    with _lock:
        alive = all(proc.poll() is None for proc, _, _ in _children.values())
        if _slots and alive and not rescan:
            return list(_slots)
        return _assign()


def _blocks(udids: list[str]) -> dict[str, int]:
    """Which Mac port each device's block starts at.

    A pinned or unnamed single device is always the first block: `build.py` pins
    one and reports that range, and there is nothing for it to be stable against.
    Otherwise the block comes from the store, so a phone answers on the same
    ports tomorrow as it does now.
    """
    if udids == [""] or config()["udid"]:
        return {udid: PORT_FIRST for udid in udids}
    assigned = store.slots(udids)
    return {
        udid: PORT_FIRST + slot * PORT_COUNT
        for udid, slot in sorted(assigned.items(), key=lambda pair: pair[1])
    }


def _assign() -> list[dict]:
    """Give each attached device a port block and start its iproxy."""
    global _slots
    attached = _devices()
    wanted = _blocks(sorted(attached))

    # A device that was unplugged, whose iproxy died, that has moved to another
    # block, or that has changed how it is reached: the forward we hold is not
    # the one we want, so it goes rather than being left to hold ports nothing
    # reads. The mode matters as much as the block. A -n forward started while
    # the phone was only on Wi-Fi was kept after the cable went in, because it
    # was the right block and still alive, and a network forward does not arrive
    # on the device's loopback: every call then came back "needs a token" with
    # the cable plugged in, which is the one thing it was not.
    for udid, (proc, first, network) in list(_children.items()):
        if (
            wanted.get(udid) != first
            or proc.poll() is not None
            or network != attached.get(udid, False)
        ):
            _kill(proc)
            del _children[udid]
    for udid, first in list(_borrowed.items()):
        if wanted.get(udid) != first:
            del _borrowed[udid]

    slots = []
    for udid, first in wanted.items():
        error = None
        shared = _borrowed.get(udid) == first
        if udid not in _children and not shared:
            # Another flex-ui server, or an iproxy started by hand, already
            # forwards this block. iproxy cannot share a listening port, so a
            # child here would exit at once; and because the port does answer,
            # waiting for it to listen reports success and we would respawn a
            # doomed process on every scan. Use what is there and say so.
            if _already_forwarded(first):
                _borrowed[udid] = first
                shared = True
            else:
                try:
                    network = attached.get(udid, False)
                    child = _spawn(udid, first, network=network)
                    _children[udid] = (child, first, network)
                except TransportError as exc:
                    error = exc.message
        slot = {"udid": udid or None, "first": first, "error": error}
        if shared:
            slot["shared"] = (
                "another process on this Mac already forwards these ports, so this "
                "server is using its forward. Run one server, or check that this "
                "block reaches the device you expect"
            )
        slots.append(slot)

    _slots = slots
    # One phone of two failing is reported per slot and the other still works.
    # Every one failing is the whole transport being down, which is an error.
    if slots and all(slot["error"] for slot in slots):
        raise TransportError(slots[0]["error"] or "no device could be forwarded")
    return list(slots)


def _already_forwarded(first: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", first), timeout=0.3):
            return True
    except OSError:
        return False


def _iproxy() -> str:
    path = config()["iproxy_path"]
    binary = shutil.which(path) or (path if "/" in path else None)
    if not binary:
        raise TransportError("iproxy not found. Install it with: brew install libimobiledevice")
    return binary


def _devices() -> dict[str, bool]:
    """The UDIDs to forward, each with whether it is reached over the network.

    usbmuxd carries a device paired for wireless sync as well as one on the
    cable, and iproxy reaches it with -n. Asking only for USB devices, which is
    the default, made a phone on Wi-Fi invisible: list_apps found nothing and
    said nothing about a device being there.

    Such a forward does not arrive on the device's loopback, unlike the USB one,
    so the bridge treats it as remote and refuses it without a token. Measured
    on a phone paired both ways: the app answers and says exactly that. One USB
    session to run enable_wifi is still the price of a cable-free one.

    `FLEX_MCP_UDID` pins one. A single empty string means "whichever device
    iproxy picks", the fallback when idevice_id cannot be found at all: one phone
    then still works exactly as it did.
    """
    pinned = config()["udid"]
    if pinned:
        return {pinned: _listed(pinned, network=True) and not _listed(pinned, network=False)}
    if not _idevice_id():
        return {"": False}
    usb = _listing(network=False)
    # USB wins for a device that is on both: it is the faster path and it does
    # not disappear when the phone leaves the network.
    return {**{udid: True for udid in _listing(network=True)}, **{udid: False for udid in usb}}


def _idevice_id() -> str | None:
    """Beside iproxy when it is not on PATH. Both come from libimobiledevice, and
    a client launched from Finder inherits no shell PATH, only the iproxy path it
    was configured with: so without this, two phones would quietly collapse back
    to whichever one usbmuxd offered first.
    """
    binary = shutil.which("idevice_id") or str(Path(_iproxy()).with_name("idevice_id"))
    return binary if Path(binary).exists() else None


def _listing(network: bool) -> list[str]:
    binary = _idevice_id()
    if not binary:
        return []
    try:
        shown = subprocess.run(
            [binary, "-n" if network else "-l"], capture_output=True, text=True, timeout=5
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return sorted(line.strip() for line in shown.splitlines() if line.strip())


def _listed(udid: str, network: bool) -> bool:
    return udid in _listing(network=network)


def _spawn(udid: str, first: int, network: bool = False) -> subprocess.Popen:
    binary = _iproxy()
    # Local port out, device port in: the device always binds PORT_FIRST upwards.
    pairs = [f"{first + offset}:{port}" for offset, port in enumerate(PORTS)]
    argv = [binary]
    if udid:
        argv += ["-u", udid]
    if network:
        argv += ["-n"]
    argv += pairs

    try:
        proc = subprocess.Popen(
            argv,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
    except OSError as exc:
        raise TransportError(f"could not run {binary}: {exc}") from exc

    # Drained in the background. Left unread, a chatty iproxy fills the pipe
    # buffer and blocks on its own stderr.
    label = udid[-6:] if udid else "device"
    threading.Thread(target=_drain, args=(proc, label), daemon=True).start()

    if not _wait_until_listening(proc, first):
        proc.terminate()
        detail = (proc.stderr.read() or "").strip() if proc.stderr else ""
        raise TransportError(
            f"iproxy did not start listening on {first}" + (f": {detail}" if detail else "")
        )
    return proc


def _wait_until_listening(proc: subprocess.Popen, first: int) -> bool:
    """A blind sleep is the usual way to do this and it is wrong twice over: too
    short on a loaded machine, and wasted time on a fast one. Ask the port."""
    deadline = time.monotonic() + _READY_TIMEOUT
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return False  # already gone: ports in use, or no such device
        try:
            with socket.create_connection(("127.0.0.1", first), timeout=0.2):
                return True
        except OSError:
            time.sleep(_READY_STEP)
    return proc.poll() is None


def _drain(proc: subprocess.Popen, label: str) -> None:
    if not proc.stderr:
        return
    for line in proc.stderr:
        text = line.strip()
        if text:
            print(f"[flex-mcp] iproxy {label}: {text}", file=sys.stderr, flush=True)


def _kill(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()


def stop_transport() -> None:
    global _slots
    with _lock:
        children, _slots = list(_children.values()), []
        _children.clear()
        _borrowed.clear()
    for proc, _, _ in children:
        _kill(proc)


atexit.register(stop_transport)
