# SPDX-License-Identifier: GPL-3.0-or-later
"""The directory, and what happens when an app's port stops being its port.

No sockets and no device: every one of these is arithmetic or a decision about
retrying, and both are things a live phone would hide rather than prove.
"""

import pytest

from bridge import client, discovery
from config import PORT_COUNT, PORT_FIRST
from errors import BridgeError, TransportError
from tools import _base

SECOND_DEVICE = PORT_FIRST + PORT_COUNT


@pytest.fixture
def directory(monkeypatch):
    """Answer `apps` with whatever a test asks for, and count the calls."""
    state: dict = {"apps": None, "raise": None, "calls": []}

    def fake_call(port, cmd, args=None, timeout=15.0, force_usb=False):
        state["calls"].append((port, cmd, timeout))
        if state["raise"] is not None:
            raise state["raise"]
        return {"apps": state["apps"], "directoryPort": port}

    monkeypatch.setattr(discovery, "call", fake_call)
    return state


def test_directory_decides_which_ports_are_probed(directory):
    directory["apps"] = [
        {"bundleIdentifier": "com.apple.springboard", "port": PORT_FIRST, "pid": 70},
        {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST + 7, "pid": 900},
    ]
    assert discovery._ports({"first": PORT_FIRST}) == [PORT_FIRST, PORT_FIRST + 7]


def test_a_second_device_shifts_by_its_block(directory):
    """The directory reports device ports. Two phones bind the same ones, so the
    offset within the block is the only part that carries over."""
    directory["apps"] = [{"bundleIdentifier": "x", "port": PORT_FIRST + 7, "pid": 1}]
    assert discovery._ports({"first": SECOND_DEVICE}) == [SECOND_DEVICE + 7]


@pytest.mark.parametrize(
    "state",
    [
        {"raise": TransportError("nothing there")},
        {"raise": BridgeError("unknown command apps")},
        {"apps": []},
        {"apps": "not a list"},
    ],
)
def test_no_usable_directory_falls_back_to_the_whole_block(directory, state):
    """An older dylib, or a phone with no tweak in SpringBoard, must keep
    working exactly as it did: probe all sixteen and see who answers."""
    directory.update(state)
    assert discovery._ports({"first": PORT_FIRST}) == list(
        range(PORT_FIRST, PORT_FIRST + PORT_COUNT)
    )


def test_a_port_the_directory_invented_is_dropped_not_crashed_on(directory):
    directory["apps"] = [{"bundleIdentifier": "x"}, {"port": "47307"}, {"port": None}]
    assert discovery._ports({"first": PORT_FIRST}) == list(
        range(PORT_FIRST, PORT_FIRST + PORT_COUNT)
    )


def test_a_busy_app_is_asked_twice_before_being_given_up_on(monkeypatch):
    """A phone in a video call can leave the main thread a second behind, and an
    app that drops out of one scan and back into the next is worse than a scan
    that takes longer."""
    tries: list[float] = []

    def fake_call(port, cmd, args=None, timeout=15.0, force_usb=False):
        tries.append(timeout)
        if len(tries) == 1:
            raise TransportError("timed out", timed_out=True)
        return {"bundleIdentifier": "com.facebook.Messenger"}

    monkeypatch.setattr(discovery, "call", fake_call)
    assert discovery._identify(PORT_FIRST)["bundleIdentifier"] == "com.facebook.Messenger"
    assert len(tries) == 2
    assert tries[1] > tries[0]


def test_a_silent_port_is_not_asked_twice(monkeypatch):
    """Fifteen of sixteen ports are usually silent. Retrying those is how a scan
    gets slow enough that an agent stops calling it."""
    tries: list[int] = []

    def fake_call(port, cmd, args=None, timeout=15.0, force_usb=False):
        tries.append(port)
        raise TransportError("connection refused")

    monkeypatch.setattr(discovery, "call", fake_call)
    with pytest.raises(TransportError):
        discovery._identify(PORT_FIRST)
    assert len(tries) == 1


def test_a_reset_says_what_to_do_about_it(monkeypatch):
    """iproxy accepts before it asks the device, so a dead app arrives as a
    reset. Left as [Errno 54] it reads as a network fault, which is the one
    thing it never is."""
    dropped: list[bool] = []
    monkeypatch.setattr(discovery, "forget", lambda: dropped.append(True))

    message = client._nothing_listening(
        47316, "127.0.0.1:47316", OSError(54, "Connection reset by peer")
    )
    assert "app=" in message
    assert "relaunched" in message
    assert dropped == [True]


@pytest.fixture
def moved(monkeypatch):
    """A tool call whose app is somewhere else by the time it lands.

    `stale` is what the scan cache still believes, `now` is where the app
    actually is, and only dropping the cache tells the two apart, which is the
    whole behaviour under test.
    """
    state: dict = {"stale": PORT_FIRST + 3, "now": PORT_FIRST + 7, "sent": [], "fresh": False}

    def fake_resolve(hint=None):
        port = state["now"] if state["fresh"] else state["stale"]
        if port is None:
            raise BridgeError("no app matching")
        return {"port": port, "bundleIdentifier": "com.facebook.Messenger"}

    def fake_call(port, cmd, args=None, timeout=15.0, force_usb=False):
        state["sent"].append(port)
        if port != state["now"]:
            raise TransportError("nothing listening")
        return {"ok": True}

    monkeypatch.setattr(_base, "resolve", fake_resolve)
    monkeypatch.setattr(_base, "call", fake_call)
    monkeypatch.setattr(discovery, "forget", lambda: state.__setitem__("fresh", True))
    return state


def test_an_app_that_moved_is_followed_once(moved):
    """An app jetsammed mid-call comes back on another port. Every tool failing
    until someone runs list_apps by hand is a worse answer than asking again."""
    assert _base.ask("com.facebook.Messenger", "info") == {"ok": True}
    assert moved["sent"] == [PORT_FIRST + 3, PORT_FIRST + 7]


def test_the_same_port_failing_twice_is_reported(moved, monkeypatch):
    """Nothing is gained by sending a command that writes at a process that may
    have run it already, so only a port that actually changed is followed."""
    moved["now"] = moved["stale"]

    def always_fails(port, cmd, args=None, timeout=15.0, force_usb=False):
        moved["sent"].append(port)
        raise TransportError("nothing listening")

    monkeypatch.setattr(_base, "call", always_fails)
    with pytest.raises(TransportError):
        _base.ask("com.facebook.Messenger", "info")
    assert moved["sent"] == [PORT_FIRST + 3]


def test_an_app_that_is_gone_entirely_is_refused_before_anything_is_sent(moved):
    moved["stale"] = None
    with pytest.raises(BridgeError):
        _base.ask("com.facebook.Messenger", "info")
    assert moved["sent"] == []
