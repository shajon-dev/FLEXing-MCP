# SPDX-License-Identifier: GPL-3.0-or-later
"""The server, its tool table and the wire protocol, driven over real stdio
against the fake bridge: no device attached.

These are the Node suite's checks. Where one of them pins an exact string or an
exact size it is because that is what broke once; see the comments.
"""

import json

from config import PORT_FIRST
from conftest import TOKEN, StdioClient
from fake_bridge import FakeBridge


def test_list_apps_discovers_the_bridge(client: StdioClient) -> None:
    found = StdioClient.payload(client.call("list_apps"))
    answering = [app for app in found["apps"] if app.get("answering") is not False]
    assert [app["bundleIdentifier"] for app in answering] == ["dev.flexing-mcp.NOT-A-REAL-APP"]


def test_list_apps_names_an_app_that_is_registered_but_silent(client: StdioClient) -> None:
    """The fake's directory names a second app on a port nothing serves, which
    is what a suspended app looks like. It has to be listed and marked, not
    dropped: a phone has several, and dropping them reported "no such app" for
    something the device knows all about.
    """
    found = StdioClient.payload(client.call("list_apps"))
    silent = [app for app in found["apps"] if app.get("answering") is False]
    assert [app["bundleIdentifier"] for app in silent] == ["dev.flexing-mcp.GONE"]
    assert "foreground" in silent[0]["note"]


def test_list_apps_reports_wifi_transport(client: StdioClient) -> None:
    assert StdioClient.payload(client.call("list_apps"))["transport"] == "wifi"


def test_list_apps_names_the_scanned_ports(client: StdioClient) -> None:
    assert StdioClient.payload(client.call("list_apps"))["scannedPorts"] == "47300-47315"


def test_transport_reports_the_state_without_a_device(client: StdioClient) -> None:
    """The one question that used to be answerable only by reading an error
    string, which is how a half-switched transport went unnoticed."""
    state = StdioClient.payload(client.call("transport"))
    assert (state["transport"], state["host"], state["tokenHeld"]) == ("wifi", "127.0.0.1", True)
    assert state["devicePorts"] == f"{PORT_FIRST}-{PORT_FIRST + 15}"


def test_transport_switches_both_ways_with_nothing_attached(client: StdioClient) -> None:
    """Going back to Wi-Fi used to mean enable_wifi, which runs over USB: with
    the cable out there was no way back, and no way out of Wi-Fi either without
    reaching the phone. Neither direction touches the device now.
    """
    try:
        assert StdioClient.payload(client.call("transport", {"mode": "usb"}))["transport"] == "usb"
        back = StdioClient.payload(client.call("transport", {"mode": "wifi"}))
        assert (back["transport"], back["host"]) == ("wifi", "127.0.0.1")
        assert back["tokenHeld"] is True  # kept, not cleared by the trip through USB
    finally:
        client.call("transport", {"mode": "wifi", "host": "127.0.0.1", "token": TOKEN})


def test_force_reaches_the_bridge(client: StdioClient, bridge: FakeBridge) -> None:
    """The refusal lives in the app, so the flag is only useful if it travels."""
    client.call("find_instances", {"class": "UIView", "force": True})
    assert bridge.seen_args["instances"]["force"] is True


def test_force_is_left_out_when_not_asked_for(client: StdioClient, bridge: FakeBridge) -> None:
    """Sent as false it would read as an answer, and the bridge's own default is
    the one thing it must not override."""
    client.call("find_instances", {"class": "UIView"})
    assert "force" not in bridge.seen_args["instances"]


def test_a_file_can_be_read_from_the_end(client: StdioClient, bridge: FakeBridge) -> None:
    """Only the first bytes were reachable, so the tail of a growing log was
    not: a 195KB trace file meant its oldest 14KB and nothing else."""
    client.call("browse_files", {"path": "/tmp/x.log", "offset": -4096})
    assert bridge.seen_args["files"]["offset"] == -4096


def test_a_struct_value_travels_as_an_array(client: StdioClient, bridge: FakeBridge) -> None:
    """A transform is six numbers and the member's own encoding says so, so it
    needs no named type -- but only if the list arrives as a list."""
    client.call(
        "set_property",
        {"name": "transform", "value": [1.08884, 0, 0, 1.08884, 0, 39], "address": "0x1"},
    )
    assert bridge.seen_args["set"]["value"] == [1.08884, 0, 0, 1.08884, 0, 39]


def test_token_is_sent_on_wifi(client: StdioClient, bridge: FakeBridge) -> None:
    """Wi-Fi is the only mode that authenticates: over USB the bridge trusts a
    loopback peer, and sending a token there would be noise."""
    client.call("list_apps")
    assert bridge.seen_token == TOKEN


def test_view_hierarchy_passes_through(client: StdioClient) -> None:
    tree = StdioClient.payload(client.call("view_hierarchy", {"depth": 5}))
    assert tree["roots"][0]["class"] == "UIWindow"


def test_screenshot_returns_image_content(client: StdioClient) -> None:
    content = client.call("screenshot")["content"]
    assert content[0]["type"] == "image"


def test_screenshot_carries_the_png_mime_type(client: StdioClient) -> None:
    assert client.call("screenshot")["content"][0]["mimeType"] == "image/png"


def test_screenshot_strips_base64_from_the_text_part(client: StdioClient) -> None:
    """The picture is already the image block. A second copy as text is tens of
    thousands of characters of context spent on something unreadable."""
    content = client.call("screenshot")["content"]
    assert "iVBOR" not in content[1]["text"]
    assert json.loads(content[1]["text"])["width"] == 1


def test_select_element_names_the_element(client: StdioClient) -> None:
    picked = StdioClient.payload(client.call("select_element", {"x": 100, "y": 200}))
    assert picked["selected"]["class"] == "UIButton"


def test_select_element_returns_the_stack(client: StdioClient) -> None:
    picked = StdioClient.payload(client.call("select_element", {"x": 100, "y": 200}))
    assert len(picked["stackAtPoint"]) == 2


def test_select_element_returns_the_dump_in_one_reply(client: StdioClient) -> None:
    picked = StdioClient.payload(client.call("select_element", {"x": 100, "y": 200}))
    assert picked["details"]["control"]


def test_inspect_class_falls_back_to_a_search(client: StdioClient) -> None:
    """The fake has no class_info, so it refuses: a BridgeError, which means
    the name is not an exact class and the search is the right answer."""
    found = StdioClient.payload(client.call("inspect_class", {"name": "UIButton"}))
    assert len(found["matches"]) == 2
    assert "No class is named exactly" in found["note"]


def test_a_large_reply_is_still_valid_json(client: StdioClient) -> None:
    """Indented, this one is over the ceiling; compact it fits. It used to come
    back as a fragment that would not parse."""
    body = client.call("accessibility_tree")["content"][0]["text"]
    assert json.loads(body)["roots"][0]["class"] == "UIAccessibilityElement"


def test_a_large_reply_is_not_truncated_mid_value(client: StdioClient) -> None:
    body = client.call("accessibility_tree")["content"][0]["text"]
    assert len(json.loads(body)["roots"]) == 500


def test_an_oversized_reply_reports_itself_in_valid_json(client: StdioClient) -> None:
    """It cannot fit any way, so the payload is dropped. What comes back has to
    stay parseable, which is why this is not raised as a ToolError: the SDK
    would prefix the text and stop it parsing."""
    result = client.call("user_defaults")
    body = json.loads(result["content"][0]["text"])
    assert body["error"] == "reply too large"
    assert result["isError"] is True


def test_the_oversized_reply_says_how_to_narrow_it(
    client: StdioClient, by_name: dict[str, dict]
) -> None:
    body = json.loads(client.call("user_defaults")["content"][0]["text"])
    assert body["limit"] == 100_000
    assert body["bytes"] > body["limit"]
    # The hint has to name a parameter the tool really takes. It once pointed
    # every caller at depth and max_nodes, which inspect_class does not declare,
    # so its only failure mode told the agent to do something impossible.
    knobs = set(by_name["user_defaults"]["inputSchema"].get("properties", {}))
    assert knobs, "user_defaults should declare parameters"
    assert any(knob in body["hint"] for knob in knobs), body["hint"]


def test_bridge_errors_surface_as_is_error(client: StdioClient) -> None:
    """The fake has no network_log command, so it refuses. A refusal is a
    result the agent should read, not a protocol failure."""
    result = client.call("network_log")
    assert result["isError"] is True
    assert "unknown command network_log" in result["content"][0]["text"]


def test_unknown_app_names_the_alternatives(client: StdioClient) -> None:
    result = client.call("view_hierarchy", {"app": "nope"})
    assert result["isError"] is True
    assert "dev.flexing-mcp.NOT-A-REAL-APP" in result["content"][0]["text"]


def test_app_can_be_named_by_port(client: StdioClient) -> None:
    """A port is one of the things `app` accepts, and the only one that is
    unambiguous when two apps share a bundle prefix."""
    tree = StdioClient.payload(client.call("view_hierarchy", {"app": "47300"}))
    assert tree["roots"][0]["class"] == "UIWindow"


def test_absent_arguments_are_not_sent_as_null(client: StdioClient, bridge: FakeBridge) -> None:
    """Every optional parameter defaults to None in Python. Forwarded as null,
    the bridge would read it as the answer instead of applying its default."""
    client.call("view_hierarchy", {"depth": 5})
    assert bridge.seen_args["hierarchy"] == {"depth": 5}


def test_forced_defaults_are_always_sent(client: StdioClient, bridge: FakeBridge) -> None:
    """These two the server decides rather than the bridge, so they go on the
    wire even when the caller said nothing."""
    client.call("select_element", {"x": 1, "y": 2})
    assert bridge.seen_args["select"]["details"] is True
    client.call("flex_explorer")
    assert bridge.seen_args["explorer"]["action"] == "toggle"


def test_reserved_word_arguments_reach_the_bridge_unrenamed(
    client: StdioClient, bridge: FakeBridge
) -> None:
    """A client sends `class`, and the bridge receives `class`. That the Python
    parameter in between is called `klass` is nobody else's business: and this
    is the check that catches the alias form which breaks the call."""
    client.call("find_views", {"class": "UIButton"})
    assert bridge.seen_args["find_views"] == {"class": "UIButton"}


def test_a_port_works_as_a_number_not_only_a_string(client: StdioClient) -> None:
    """A client coerces "47300" to 47300 before it reaches the server, so a port
    is useless as a selector unless the schema takes an int. That made two
    devices running one bundle id a dead end."""
    found = StdioClient.payload(client.call("app_info", {"app": PORT_FIRST}))
    assert found["bundleIdentifier"] == "dev.flexing-mcp.NOT-A-REAL-APP"
