# .agents

The reference material behind `AGENTS.md`. `AGENTS.md` holds the rules and
enough of the shape of the project to start; everything that is detail lives
here, by category, so a rule stays one line and its background stays findable.

| Where | What |
|---|---|
| [`architecture/layout.md`](architecture/layout.md) | What each file and directory is |
| [`architecture/constraints.md`](architecture/constraints.md) | The in-process facts that cost real debugging time |
| [`build/building.md`](build/building.md) | Every make target, `build.py` and its flags |
| [`build/editor.md`](build/editor.md) | clangd, `.clangd`, and why format-on-save is off |
| [`mcp/adding-a-capability.md`](mcp/adding-a-capability.md) | Adding a bridge command and the tool that calls it |
| [`mcp/multi-device.md`](mcp/multi-device.md) | Two phones at once: port blocks, UDIDs, which app a tool means |
| [`devices/working-with-devices.md`](devices/working-with-devices.md) | What the phone does to you while you drive it |

Write a new page here rather than growing `AGENTS.md`. A page is for what stays
true; nothing here narrates a debugging session.
