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
    assert [port for port, _ in discovery._ports({"first": PORT_FIRST})] == [
        PORT_FIRST,
        PORT_FIRST + 7,
    ]


def test_a_second_device_shifts_by_its_block(directory):
    """The directory reports device ports. Two phones bind the same ones, so the
    offset within the block is the only part that carries over."""
    directory["apps"] = [{"bundleIdentifier": "x", "port": PORT_FIRST + 7, "pid": 1}]
    assert [port for port, _ in discovery._ports({"first": SECOND_DEVICE})] == [SECOND_DEVICE + 7]


def test_each_port_travels_with_what_the_directory_said(directory):
    """A port that does not answer still has to be nameable, which needs the
    registry entry to arrive beside it."""
    entry = {"bundleIdentifier": "com.apple.Spotlight", "port": PORT_FIRST + 1, "pid": 8}
    directory["apps"] = [entry]
    assert discovery._ports({"first": PORT_FIRST}) == [(PORT_FIRST + 1, entry)]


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
    assert discovery._ports({"first": PORT_FIRST}) == [
        (port, None) for port in range(PORT_FIRST, PORT_FIRST + PORT_COUNT)
    ]


def test_a_port_the_directory_invented_is_dropped_not_crashed_on(directory):
    directory["apps"] = [{"bundleIdentifier": "x"}, {"port": "47307"}, {"port": None}]
    assert discovery._ports({"first": PORT_FIRST}) == [
        (port, None) for port in range(PORT_FIRST, PORT_FIRST + PORT_COUNT)
    ]


def test_a_port_is_asked_once(monkeypatch):
    """A registered port that does not answer is usually a suspended app, and a
    phone has several. Measured on a real one: such a port holds the connection
    open to the deadline, so a retry buys nothing and doubles every scan."""
    tries: list[int] = []

    def fake_call(port, cmd, args=None, timeout=15.0, force_usb=False):
        tries.append(port)
        raise TransportError("timed out", timed_out=True)

    monkeypatch.setattr(discovery, "call", fake_call)
    with pytest.raises(TransportError):
        discovery._identify(PORT_FIRST)
    assert len(tries) == 1


def test_a_registered_app_that_is_asleep_is_named_not_dropped():
    """It used to vanish from the scan, so an app the phone knows all about came
    back as "no such app"."""
    entry = {"bundleIdentifier": "com.apple.Spotlight", "pid": 8, "port": PORT_FIRST + 1}
    asleep = discovery._asleep({"udid": "abc"}, PORT_FIRST + 1, entry)
    assert asleep["answering"] is False
    assert asleep["bundleIdentifier"] == "com.apple.Spotlight"
    assert "foreground" in asleep["note"]


def test_a_silent_port_nobody_claimed_stays_silent():
    assert discovery._asleep({"udid": "abc"}, PORT_FIRST + 9, None) is None


def test_an_app_that_is_asleep_is_refused_with_the_thing_to_do(monkeypatch):
    asleep = {"bundleIdentifier": "com.apple.Spotlight", "port": PORT_FIRST + 1, "answering": False}
    monkeypatch.setattr(discovery, "discover", lambda: [asleep])
    with pytest.raises(BridgeError, match="foreground"):
        discovery.resolve("spotlight")


def test_the_one_app_answering_is_not_a_choice(monkeypatch):
    """Registered but suspended apps must not turn a single live app into an
    ambiguous one: that would make every tool need an explicit app."""
    awake = {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST + 2}
    asleep = {"bundleIdentifier": "com.apple.Spotlight", "port": PORT_FIRST + 1, "answering": False}
    monkeypatch.setattr(discovery, "discover", lambda: [asleep, awake])
    assert discovery.resolve() == awake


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


def test_a_stale_registration_does_not_make_a_name_ambiguous(monkeypatch):
    """Read off a phone in a live video call: com.facebook.Messenger was listed
    twice, sleeping on the port it used to hold and answering on the port it
    holds now. Refusing to choose made the bundle id useless exactly when it
    matters most."""
    awake = {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST + 8, "udid": "x"}
    stale = {
        "bundleIdentifier": "com.facebook.Messenger",
        "port": PORT_FIRST + 2,
        "udid": "x",
        "answering": False,
    }
    monkeypatch.setattr(discovery, "discover", lambda: [stale, awake])
    assert discovery.resolve("com.facebook.Messenger") == awake


def test_the_same_app_on_two_phones_is_still_a_choice(monkeypatch):
    here = {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST, "hardware": "A"}
    there = {
        "bundleIdentifier": "com.facebook.Messenger",
        "port": SECOND_DEVICE,
        "hardware": "B",
    }
    monkeypatch.setattr(discovery, "discover", lambda: [here, there])
    with pytest.raises(BridgeError, match="bundle@udid"):
        discovery.resolve("com.facebook.Messenger")


def test_a_device_that_wants_a_token_says_so(directory):
    """A phone reached over the network, not the cable, is remote as far as the
    bridge is concerned, so every port on it refuses. The scan dropped all
    sixteen without a word and the phone looked absent when it was locked out."""
    directory["raise"] = BridgeError("remote access needs a token; run set_token over USB first")
    slot = {"first": PORT_FIRST, "udid": "x", "error": None}

    assert discovery._ports(slot) == []
    assert "USB once" in slot["needsToken"]


def test_a_refusal_that_is_not_about_a_token_still_scans_the_block(directory):
    directory["raise"] = BridgeError("unknown command apps")
    slot = {"first": PORT_FIRST, "udid": "x", "error": None}

    assert len(discovery._ports(slot)) == PORT_COUNT
    assert "needsToken" not in slot


def test_an_extension_does_not_claim_its_app_s_bundle_id(monkeypatch):
    """Read off a phone: com.facebook.Messenger registers, and so does
    com.facebook.Messenger.NotificationServiceExtension. A substring match made
    the app's own bundle id ambiguous with its extension."""
    app = {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST + 8}
    extension = {
        "bundleIdentifier": "com.facebook.Messenger.NotificationServiceExtension",
        "port": PORT_FIRST + 2,
    }
    monkeypatch.setattr(discovery, "discover", lambda: [extension, app])
    assert discovery.resolve("com.facebook.Messenger") == app


def test_a_partial_name_still_matches_an_extension(monkeypatch):
    extension = {
        "bundleIdentifier": "com.facebook.Messenger.NotificationServiceExtension",
        "port": PORT_FIRST + 2,
    }
    monkeypatch.setattr(discovery, "discover", lambda: [extension])
    assert discovery.resolve("notificationservice") == extension


@pytest.mark.parametrize("at", ["@", "\uff20", "\ufe6b"])
def test_bundle_at_udid_takes_a_wide_at_sign(monkeypatch, at):
    """Reported from a phone: a bundle id and a UDID joined by a fullwidth
    at-sign resolved to nothing while the app was listed, because the separator
    is matched as a literal and only the ASCII one counted."""
    app = {"bundleIdentifier": "com.facebook.Messenger", "port": PORT_FIRST + 2, "udid": "ab402e"}
    monkeypatch.setattr(discovery, "discover", lambda: [app])
    assert discovery.resolve(f"com.facebook.Messenger{at}402E") == app
