# SPDX-License-Identifier: GPL-3.0-or-later
"""Two phones at once: the port blocks, and telling their apps apart.

No iproxy and no device here: _spawn is replaced, because what is worth
checking is the arithmetic that decides which Mac port reaches which phone.
"""

import pytest

from bridge import discovery, transport
from config import PORT_COUNT, PORT_FIRST, config, set_wifi, use_wifi
from errors import BridgeError


class FakeProc:
    def __init__(self) -> None:
        self.alive = True

    def poll(self) -> int | None:
        return None if self.alive else 1

    def terminate(self) -> None:
        self.alive = False

    def wait(self, timeout: float | None = None) -> int:
        return 1

    def kill(self) -> None:
        self.alive = False


@pytest.fixture
def forwards(monkeypatch, tmp_path):
    """Let a test say which devices are attached, and see what was forwarded.

    The store goes to tmp_path: a test must never reach the real one, which is
    the user's own record of which phone owns which ports.
    """
    attached: list[str] = []
    started: dict[str, int] = {}
    taken: set[int] = set()
    over_network: set[str] = set()

    monkeypatch.setenv("FLEX_MCP_STATE", str(tmp_path / "devices.db"))
    monkeypatch.setattr(transport, "_devices", lambda: {udid: False for udid in attached})
    # Answered for real, this reaches 127.0.0.1 and so depends on whether the
    # machine running the tests happens to have a forward up.
    monkeypatch.setattr(transport, "_already_forwarded", lambda first: first in taken)

    def fake_spawn(udid, first, network=False):
        started[udid] = first
        if network:
            over_network.add(udid)
        return FakeProc()

    monkeypatch.setattr(transport, "_spawn", fake_spawn)
    transport.stop_transport()
    yield attached, started, taken
    transport.stop_transport()


def test_each_device_gets_its_own_block(forwards):
    attached, started, _ = forwards
    attached[:] = ["AAA", "BBB"]

    slots = transport.ensure_transport(rescan=True)

    assert [slot["first"] for slot in slots] == [PORT_FIRST, PORT_FIRST + PORT_COUNT]
    assert started == {"AAA": PORT_FIRST, "BBB": PORT_FIRST + PORT_COUNT}
    assert [slot["udid"] for slot in slots] == ["AAA", "BBB"]


def test_a_device_keeps_its_block_when_the_other_is_unplugged(forwards):
    attached, started, _ = forwards
    attached[:] = ["AAA", "BBB"]
    transport.ensure_transport(rescan=True)
    started.clear()

    attached.remove("AAA")
    slots = transport.ensure_transport(rescan=True)

    # The whole point of the store: a port an agent was handed stays that
    # phone's port. BBB does not slide down into the block AAA vacated, and its
    # forward is not torn down and respawned.
    assert slots == [{"udid": "BBB", "first": PORT_FIRST + PORT_COUNT, "error": None}]
    assert started == {}


def test_a_block_survives_a_restart(forwards):
    attached, started, _ = forwards
    attached[:] = ["AAA", "BBB"]
    transport.ensure_transport(rescan=True)

    # A fresh process: no children, no cached slots, only the store.
    transport.stop_transport()
    started.clear()
    attached[:] = ["BBB"]

    assert transport.ensure_transport(rescan=True)[0]["first"] == PORT_FIRST + PORT_COUNT
    assert started == {"BBB": PORT_FIRST + PORT_COUNT}


def test_a_pinned_device_always_takes_the_first_block(forwards, monkeypatch):
    """build.py pins one device and reports that range."""
    attached, _, _ = forwards
    attached[:] = ["AAA", "BBB"]
    transport.ensure_transport(rescan=True)

    transport.stop_transport()
    monkeypatch.setattr(transport, "config", lambda: {"mode": "usb", "udid": "BBB"})
    attached[:] = ["BBB"]

    assert transport.ensure_transport(rescan=True)[0]["first"] == PORT_FIRST


def test_one_phone_failing_leaves_the_other_working(forwards, monkeypatch):
    from errors import TransportError

    attached, _, _ = forwards
    attached[:] = ["AAA", "BBB"]

    def half_broken(udid, first, network=False):
        if udid == "AAA":
            raise TransportError("iproxy did not start listening on 47300")
        return FakeProc()

    monkeypatch.setattr(transport, "_spawn", half_broken)
    slots = transport.ensure_transport(rescan=True)

    assert slots[0]["error"] and slots[1]["error"] is None


def test_scan_covers_every_block(forwards):
    attached, _, _ = forwards
    attached[:] = ["AAA", "BBB"]
    transport.ensure_transport(rescan=True)

    assert discovery.scanned() == f"{PORT_FIRST}-{PORT_FIRST + 2 * PORT_COUNT - 1}"
    assert [d["udid"] for d in discovery.devices()] == ["AAA", "BBB"]


def _two_phones(monkeypatch, bundle="dev.flexing-mcp.NOT-A-REAL-APP"):
    apps = [
        {"port": PORT_FIRST, "udid": "AAA", "bundleIdentifier": bundle, "hardware": "iPhone12,8"},
        {
            "port": PORT_FIRST + PORT_COUNT,
            "udid": "BBB",
            "bundleIdentifier": bundle,
            "hardware": "iPhone17,2",
        },
    ]
    monkeypatch.setattr(discovery, "discover", lambda fresh=False: apps)
    return apps


def test_the_same_app_on_two_phones_is_resolved_by_port(monkeypatch):
    apps = _two_phones(monkeypatch)
    assert discovery.resolve(str(PORT_FIRST + PORT_COUNT)) is apps[1]


def test_a_udid_picks_one_phone(monkeypatch):
    apps = _two_phones(monkeypatch)
    assert discovery.resolve("BBB") is apps[1]


def test_an_ambiguous_bundle_id_names_both_rather_than_guessing(monkeypatch):
    _two_phones(monkeypatch)
    with pytest.raises(BridgeError) as caught:
        discovery.resolve("dev.flexing-mcp.NOT-A-REAL-APP")
    message = caught.value.message
    assert "matches 2 apps" in message
    assert "iPhone12,8" in message and "iPhone17,2" in message


def test_idevice_id_is_found_beside_iproxy(tmp_path, monkeypatch):
    """A client launched from Finder has no shell PATH, only the iproxy path."""
    fake = tmp_path / "idevice_id"
    fake.write_text("#!/bin/sh\necho AAA\necho BBB\n")
    fake.chmod(0o755)
    (tmp_path / "iproxy").write_text("")

    monkeypatch.setattr(transport.shutil, "which", lambda name: None)
    monkeypatch.setattr(
        transport, "config", lambda: {"udid": None, "iproxy_path": str(tmp_path / "iproxy")}
    )

    # Both listings come from the same stub, so both phones look network-paired
    # until the USB listing overrides them: what matters here is that the binary
    # beside iproxy was found and run at all.
    assert transport._devices() == {"AAA": False, "BBB": False}


def test_a_block_another_process_forwards_is_used_not_fought_over(forwards):
    """iproxy cannot share a listening port, so a child started here exits at
    once. The port does answer though, so waiting for it to listen reports
    success and the old code respawned a doomed process on every scan: five of
    them in one rescan, on a Mac with another server running."""
    attached, started, taken = forwards
    attached[:] = ["AAA"]
    taken.add(PORT_FIRST)

    slots = transport.ensure_transport(rescan=True)

    assert started == {}
    assert slots[0]["first"] == PORT_FIRST
    assert "already forwards" in slots[0]["shared"]


def test_a_borrowed_block_is_not_spawned_into_on_the_next_scan(forwards):
    attached, started, taken = forwards
    attached[:] = ["AAA"]
    taken.add(PORT_FIRST)
    transport.ensure_transport(rescan=True)

    transport.ensure_transport(rescan=True)

    assert started == {}


def test_the_other_device_still_gets_its_own_forward(forwards):
    """One block being held by someone else must not stop the second phone."""
    attached, started, taken = forwards
    attached[:] = ["AAA", "BBB"]
    taken.add(PORT_FIRST)

    slots = transport.ensure_transport(rescan=True)

    assert started == {"BBB": PORT_FIRST + PORT_COUNT}
    assert [slot.get("shared") is not None for slot in slots] == [True, False]


def test_a_phone_on_wifi_is_forwarded_too(monkeypatch, tmp_path):
    """usbmuxd carries a device paired for wireless sync as well as one on the
    cable. Asking only for USB, which is the default, made a phone on Wi-Fi
    invisible: the scan found nothing and said nothing about a device being
    there. iproxy reaches it with -n, and the forward still lands on the
    device's loopback, so no token is involved.
    """
    monkeypatch.setenv("FLEX_MCP_STATE", str(tmp_path / "devices.db"))
    monkeypatch.setattr(transport, "_already_forwarded", lambda first: False)
    monkeypatch.setattr(transport, "_listing", lambda network: ["WIFI"] if network else ["USB"])
    monkeypatch.setattr(transport, "_idevice_id", lambda: "/usr/bin/idevice_id")
    flags: dict[str, bool] = {}

    def fake_spawn(udid, first, network=False):
        flags[udid] = network
        return FakeProc()

    monkeypatch.setattr(transport, "_spawn", fake_spawn)
    transport.stop_transport()
    try:
        transport.ensure_transport(rescan=True)
        assert flags == {"USB": False, "WIFI": True}
    finally:
        transport.stop_transport()


def test_usb_wins_for_a_phone_on_both(monkeypatch, tmp_path):
    """A device paired for wireless sync and plugged in is listed twice. USB is
    the faster path and does not vanish when the phone leaves the network."""
    monkeypatch.setattr(transport, "_idevice_id", lambda: "/usr/bin/idevice_id")
    monkeypatch.setattr(transport, "_listing", lambda network: ["BOTH"])
    assert transport._devices() == {"BOTH": False}


def test_a_network_forward_goes_when_the_cable_arrives(forwards, monkeypatch) -> None:
    """Read off a real Mac: the SE was forwarded with -n while it was only on
    Wi-Fi, then plugged in. The child was the right block and still alive, so it
    was kept, and a network forward does not land on the device's loopback: every
    call came back "this device needs a token" with the cable in, which sent two
    sessions after a token that was never the problem.
    """
    attached, _, _ = forwards
    attached[:] = ["AAA"]
    mode = {"AAA": True}
    monkeypatch.setattr(transport, "_devices", lambda: dict(mode))

    transport.ensure_transport(rescan=True)
    stale = transport._children["AAA"][0]
    assert transport._children["AAA"][2] is True

    mode["AAA"] = False
    transport.ensure_transport(rescan=True)
    assert transport._children["AAA"][2] is False
    # And the old one is not left holding the block it no longer serves.
    assert stale.poll() is not None


def test_a_trip_over_usb_keeps_the_wifi_credentials() -> None:
    """Going to USB used to clear the host and the token, so the only way back
    was enable_wifi, which runs over the cable that was missing in the first
    place. The credentials are what is held; the transport is what switches.
    """
    held = config()
    try:
        set_wifi("10.0.0.5", "t")
        use_wifi(False)
        assert config()["mode"] == "usb"
        use_wifi(True)
        now = config()
        assert (now["mode"], now["host"], now["token"]) == ("wifi", "10.0.0.5", "t")
    finally:
        set_wifi(held["host"], held["token"])
        use_wifi(held["mode"] == "wifi")
