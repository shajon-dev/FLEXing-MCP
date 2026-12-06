# Editor

`make compile-commands` writes `.clangd` at the repository root: the theos SDK,
theos includes, the project root, `libflex/`, and every one of FLEX's 40 header
directories. Without it clangd cannot resolve a single `#import` in
`FLEXBridgeCommands.m`. Re-run it after bumping the FLEX submodule, which can
add header directories.

It is generated, never committed: every path in it is absolute to whoever's
theos install wrote it. `.clangd`, `.cache/` and `compile_commands.json` are
gitignored.

`.vscode/settings.json` maps `.xm`/`.x`/`.xi`/`.xmi` to Objective-C, points
clangd at the root, and turns auto-format off: clang-format inserts a space
after `%`, which breaks every Logos directive. Leave it off.

There is no `compile_commands.json`, so clangd falls back to those flags for
every file. Logos sources are checked as plain Objective-C, so `%hook` and
`%orig` still read as errors; that is expected. `clangd --check` also reports a
count of diagnostics that the `Suppress:` list hides: to see whether a file is
really clean, run `clang -fsyntax-only` over it with the same flags.

## Python imports look wrong to the editor

`mcp/src` holds plain modules rather than a package, so everything imports by
bare name: `from config import config`, `from fake_bridge import FakeBridge`.
pytest is told where to look by `pythonpath = ["src", "tests"]` in
`mcp/pyproject.toml`, and `build.py` by a `sys.path.insert`.

An editor knows neither, so it marks every one of those imports as unresolved,
and its quick-fix offers to make them relative. **Do not take it.** There is no
`__init__.py` in either directory, so `from .fake_bridge import ...` fails at
run time with "attempted relative import with no known parent package", and the
whole suite stops collecting. The fix is to tell the checker the paths instead. Three files do, because
editors do not agree on which checker they run:

| File | Read by |
|---|---|
| `pyrightconfig.json` | pyright, and Pylance ahead of editor settings |
| `pyrefly.toml` | Pyrefly, which several editors now default to |
| `.vscode/settings.json` | Pylance, via `python.analysis.extraPaths` |

Keep all three in step. `pyrefly.toml` also needs `python-interpreter` pointing
at `mcp/.venv`: unlike pyright it ignores `venvPath`, queries whichever
interpreter launched it, and then reports every dependency as missing.

```bash
uvx pyright
uvx pyrefly check
```

Both should report zero. Neither is part of `make mcp-test`: ruff and pytest are
the gate, and these are here so the editor and the command line agree. Pyrefly
is the stricter of the two, so run it before believing an editor is clean.
