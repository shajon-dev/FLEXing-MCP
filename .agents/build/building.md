# Build

```bash
make                                  # compile-check the tweak
make -C libflex                       # the dylib with the bridge
make clean                            # when switching rootless <-> rootfull
make mcp                              # uv sync in mcp/
make mcp-test                         # the MCP checks (uv run pytest)
make compile-commands                 # .clangd for the editor
make sim                              # simulator build, no signing
./build.py                            # the deb, and uv sync for the server
./build.py --package-only             # just the deb
./build.py --release                  # every release artifact, into packages/
./build.py --install-mcp              # register the MCP server with the clients
./build.py --verify-only -u <UDID>    # ask a device about its bridge
```

## What build.py is for

The tweak and the server, and proving the bridge answers. Three jobs and no
more: build the deb, build the server, register the server.

**Signing an IPA and installing it on a device are deliberately not here.** They
need someone else's application and that device's own certificate, neither of
which belongs to this project. `--release` leaves both dylibs and their filter
plists in `packages/`; injecting and re-signing is for whatever tooling already
owns that. This is why there is no `--ipa`, no `--certificates`, and no `cyan`
or `zsign` anywhere in the repository.

With no flags it builds the deb and runs `uv sync`, then prints the one command
that registers the server. It does not write to anyone's editor configuration
unless asked: that is what `--install-mcp` is for.

## --release

Wipes `packages/` and writes the whole set: the final (non-debug) rootless deb,
`FLEXing.dylib` and `libFLEX.dylib` for a hand injection into an IPA, both
filter plists, and `SHA256SUMS` over all of them. The dylibs are copied from the
stage `make package` just wrote rather than extracted from the deb, because this
machine has no `dpkg-deb`. Ship the plists with the dylibs: they are what limits
injection to the processes named in them.

## --install-mcp

`uv sync`, then registers `flex-ui` in both clients' JSON, `~/.claude.json` and
Claude Desktop's `claude_desktop_config.json`, backing each up to
`.bak-flexing` first and refusing to touch a file that does not parse. It writes
the absolute path of this checkout, so re-run it after moving the repository.
Two things it does beyond writing the entry: it names `iproxy` outright in the
server's `env`, because the desktop app is launched from Finder and inherits no
shell PATH; and it deletes any project-scoped `flex-ui`, which would otherwise
shadow the global one. It finishes by launching the server the way a client does
and counting the tools, so a broken venv is found now rather than at the next
client restart. A client that is already running keeps its old server until it
is restarted.

## --verify-only

Forwards the port range and asks each app that answers for its `info`, so a
claim that a command works can rest on a device having said so. It picks the
device interactively when several are attached and `-u` is absent, and refuses
to guess when it cannot ask.

It reaches the bridge through `mcp/src` rather than carrying its own copy of the
protocol, which is why that layer is standard library only.

## libreflex

`make -C libreflex` **does not currently compile**, and nothing here depends on
it: neither `make` nor `build.py` builds it. Its Echo package wants
`__ptrauth_strip_asda`, which the current Swift toolchain does not provide. The
pin is upstream's latest, which fixed four of that build's five errors, and
`Reflex_XCODEFLAGS` overrides the project's iOS 13 floor because Xcode 27
refuses anything below 15.
