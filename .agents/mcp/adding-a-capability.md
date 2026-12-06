# Adding a capability

A command has to exist on both sides, and the two names are independent:

1. `FLEX_CMD("name")` in `libflex/FLEXBridgeCommands.m`, returning a
   JSON-serialisable object or filling `*error`.
2. An `@mcp.tool()` function in the right `mcp/src/tools/*.py` module that calls
   it. Nothing else in the server knows tool names.
3. A check in `mcp/tests/`.
4. The function's **docstring** is the only documentation an agent ever reads.
   Write it for a reader who cannot see the code: what it answers, what it
   costs, and which tool to reach for instead when this is the wrong one.

## Parameters

Every parameter needs `Field(description=...)`. Pydantic will generate a schema
for a bare `bool = True` quite happily, and it arrives undocumented. Reuse a
type from `params.py` where one exists rather than retyping its wording.

Optional parameters default to `None`, never to the bridge's own default:
`ask()` drops a None, and the bridge applies its default for an absent key.
Sending the default back would turn "not asked" into "asked for exactly this".

A wire name that is not a legal Python parameter needs
`Field(validation_alias="class")`, not `alias=`. The SDK calls the tool with
each field's `alias` where one is set, so an `alias` produces a correct schema
and then breaks every call.

## Replies

`MAX_TEXT` in `mcp/src/config.py` is a ceiling, not a budget: an oversized reply
must say how to narrow it, never arrive truncated. `format.text` pretty-prints
what is small, stays compact up to the ceiling, and above it returns an error
result carrying the size and a hint, with the payload dropped.

Every expected failure must leave as a `ToolError`: that is what `guarded`
does. The SDK keeps a `ToolError`'s message and throws away the message of
anything else, so a `BridgeError` raised raw reaches the agent as a bare
`Error executing tool X`, the one thing it cannot act on.
