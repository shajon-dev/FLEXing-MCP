# SPDX-License-Identifier: GPL-3.0-or-later
"""What every tool must declare, read off tools/list rather than off a table.

The SDK derives the schemas now, so checking our own data structure would prove
nothing about what a client receives.
"""

import re

import pytest

NAME = re.compile(r"^[a-z][a-z0-9_]*$")

#: Tools that deliberately take no app. The bridge is per-app, so this list
#: being wrong is a real bug rather than a style question.
NO_APP = {"list_apps", "transport"}


def test_all_tools_registered(tools: list[dict]) -> None:
    assert len(tools) == 31, [t["name"] for t in tools]


def test_names_are_unique(tools: list[dict]) -> None:
    names = [tool["name"] for tool in tools]
    assert len(set(names)) == len(names)


@pytest.mark.parametrize("field", ["name", "description", "inputSchema"])
def test_every_tool_declares(tools: list[dict], field: str) -> None:
    missing = [t.get("name") for t in tools if not t.get(field)]
    assert missing == []


def test_names_are_snake_case(tools: list[dict]) -> None:
    assert [t["name"] for t in tools if not NAME.match(t["name"])] == []


def test_descriptions_say_enough(tools: list[dict]) -> None:
    """A description is the only documentation an agent ever reads for a tool.
    Sixty characters is not a quality bar, it is a "someone wrote this" bar."""
    thin = [(t["name"], len(t["description"])) for t in tools if len(t["description"]) <= 60]
    assert thin == []


def test_schemas_are_objects(tools: list[dict]) -> None:
    assert [t["name"] for t in tools if t["inputSchema"].get("type") != "object"] == []


def test_every_property_is_described(tools: list[dict]) -> None:
    """Pydantic will generate a schema for a bare `bool = True` quite happily,
    and it arrives with no description at all."""
    undescribed = [
        (t["name"], key)
        for t in tools
        for key, spec in t["inputSchema"]["properties"].items()
        if not spec.get("description")
    ]
    assert undescribed == []


def test_required_names_exist(tools: list[dict]) -> None:
    orphans = [
        (t["name"], name)
        for t in tools
        for name in t["inputSchema"].get("required", [])
        if name not in t["inputSchema"]["properties"]
    ]
    assert orphans == []


def test_app_argument_where_it_belongs(tools: list[dict]) -> None:
    wrong = [
        t["name"]
        for t in tools
        if ("app" in t["inputSchema"]["properties"]) == (t["name"] in NO_APP)
    ]
    assert wrong == []


@pytest.mark.parametrize(
    ("tool", "required"),
    [
        ("inspect_class", "name"),
        ("get_property", "name"),
        ("set_property", "name"),
        ("call_method", "selector"),
        ("find_instances", "class"),
        ("hit_test", "x"),
        ("hit_test", "y"),
        ("enable_wifi", "host"),
        # Not required in the Node server, though it cannot do anything without
        # one. Fixed in the port, so pinned here.
        ("find_references", "address"),
    ],
)
def test_required_arguments(by_name: dict[str, dict], tool: str, required: str) -> None:
    assert required in by_name[tool]["inputSchema"].get("required", [])


def test_value_is_not_required_on_set_property(by_name: dict[str, dict]) -> None:
    """A write with no value plausibly means "set nil", so this stays optional."""
    assert "value" not in by_name["set_property"]["inputSchema"].get("required", [])


@pytest.mark.parametrize(
    ("tool", "key"),
    [("find_views", "class"), ("find_instances", "class"), ("find_views", "text")],
)
def test_reserved_word_keys_keep_their_wire_name(
    by_name: dict[str, dict], tool: str, key: str
) -> None:
    """`class` is a Python keyword, so these parameters are named `klass` and a
    `validation_alias` puts the key back. Plain `alias` would too, and would
    then break every call: the SDK passes a field's `alias` as the keyword
    argument. Pinned here because the schema alone looks right either way."""
    assert key in by_name[tool]["inputSchema"]["properties"]


@pytest.mark.parametrize(
    ("tool", "key", "default"),
    [("select_element", "details", True), ("flex_explorer", "action", "toggle")],
)
def test_defaults_the_server_forces(
    by_name: dict[str, dict], tool: str, key: str, default: object
) -> None:
    """These two are sent on every call rather than left to the bridge, so the
    default belongs in the schema where a client can see it."""
    assert by_name[tool]["inputSchema"]["properties"][key].get("default") == default


def test_select_element_contract(by_name: dict[str, dict]) -> None:
    props = by_name["select_element"]["inputSchema"]["properties"]
    assert {"address", "x", "details"} <= props.keys()


def test_view_hierarchy_takes_a_root_address(by_name: dict[str, dict]) -> None:
    assert "address" in by_name["view_hierarchy"]["inputSchema"]["properties"]


@pytest.mark.parametrize(
    "tool", ["inspect_class", "find_instances", "find_references", "heap_summary"]
)
def test_class_walking_tools_offer_a_way_through(by_name: dict[str, dict], tool: str) -> None:
    """Reading every loaded class makes iOS realize them all, and a Swift class
    that cannot be realized aborts the app: reported from Messenger during a
    call. The bridge refuses the next walk after one of those, so every tool
    that can trip it needs the escape, or the refusal is permanent.
    """
    assert "force" in by_name[tool]["inputSchema"]["properties"]
