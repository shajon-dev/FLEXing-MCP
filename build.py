#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the tweak and the MCP server, and prove the bridge answers.

    ./build.py                 the deb, and uv sync for the server
    ./build.py --release       every release artifact, into packages/
    ./build.py --install-mcp   register the server with the Claude clients
    ./build.py --verify-only   ask a device whether its bridge is answering

Signing an IPA and installing it on a device are deliberately not here. They
need someone else's application and that device's own certificate, neither of
which belongs to this project; use the tooling that owns them.
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent

UDID_RE = re.compile(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40}")

# The MCP server's bridge layer, which speaks this exact protocol and manages
# iproxy already. It imports nothing but the standard library for this reason,
# so no venv is needed here and the ports and framing have one definition.
sys.path.insert(0, str(ROOT / "mcp" / "src"))
from bridge import call as bridge_call
from bridge import discover as bridge_discover
from bridge import ensure_transport, stop_transport
from config import PORT_COUNT, PORT_FIRST, set_udid
from errors import BridgeError, TransportError


def rel(path):
    try:
        return str(Path(path).resolve().relative_to(ROOT))
    except ValueError:
        return str(path)


class _Silent(Exception):
    """The server read our handshake and said nothing back."""


class Log:
    @staticmethod
    def section():
        print()

    @staticmethod
    def info(message):
        print("[*] " + str(message))

    @staticmethod
    def warn(message):
        print("[!] " + str(message))

    @staticmethod
    def error(message):
        print("[x] " + str(message), file=sys.stderr)

    @staticmethod
    def ok(message):
        print("[+] " + str(message))


class Paths:
    def __init__(self):
        self.root = ROOT
        self.packages = ROOT / "packages"


class Control:
    """The fields of ./control that the build needs. Read rather than
    hard-coded, so renaming the package, as a fork should, doesn't silently
    stop matching its own deb."""

    def __init__(self, path):
        self.fields = {}
        for line in path.read_text(encoding="utf-8").splitlines():
            if ":" in line and not line.startswith((" ", "\t")):
                key, value = line.split(":", 1)
                self.fields[key.strip()] = value.strip()

    @property
    def package_id(self):
        return self.fields.get("Package", "dev.shajon.flexing")

    @property
    def version(self):
        return self.fields.get("Version", "0.0.0")

    @property
    def slug(self):
        """The display name as a filename: "FLEXing (MCP)" -> "FLEXing-MCP"."""
        name = self.fields.get("Name") or self.package_id
        return re.sub(r"[^A-Za-z0-9.]+", "-", name).strip("-") or "package"


class TweakBuilder:
    """`make package`, which stages FLEXing.dylib and libFLEX.dylib into one deb."""

    def __init__(self, paths, debug=True):
        self.paths = paths
        self.debug = debug
        self.control = Control(paths.root / "control")

    def output_deb(self):
        """FLEXing-MCP-v1.5.1+mcp.1-rootless.deb, rather than theos's
        dev.shajon.flexing_1.5.1+mcp.1-2+debug_iphoneos-arm64.deb: the name
        says what it is, and a build number no longer changes it."""
        label = "rootless" if not self.debug else "rootless-debug"
        return self.paths.packages / (
            self.control.slug + "-v" + self.control.version + "-" + label + ".deb"
        )

    def clean_packages(self):
        """Every run starts from an empty packages/. A stale artifact sitting
        next to a fresh one is how the wrong file ends up signed and installed.
        Scoped to packages/: the input IPA is never touched."""
        self.paths.packages.mkdir(parents=True, exist_ok=True)
        removed = 0
        for pattern in ("*.deb", "*.ipa", "*.dylib", "*.zip"):
            for stale in self.paths.packages.glob(pattern):
                stale.unlink()
                removed += 1
        if removed:
            Log.info("Cleaned " + str(removed) + " stale file(s) from " + rel(self.paths.packages))

    def build(self):
        Log.section()
        Log.info("Building the rootless package...")
        self.clean_packages()
        env = dict(os.environ)
        if not self.debug:
            env["FINALPACKAGE"] = "1"
        subprocess.run(["make", "package"], cwd=str(self.paths.root), env=env, check=True)

        produced = sorted(
            self.paths.packages.glob(self.control.package_id + "_*.deb"),
            key=lambda p: p.stat().st_mtime,
        )
        if not produced:
            raise SystemExit(
                "error: make package produced no " + self.control.package_id + "_*.deb in "
                + rel(self.paths.packages) + "."
            )
        out = self.output_deb()
        if out.exists():
            out.unlink()
        produced[-1].replace(out)
        for extra in produced[:-1]:
            extra.unlink()
        return out

    def deb(self):
        """The package a --no-build run should use: ours by name, else the
        newest raw theos output left in packages/."""
        out = self.output_deb()
        if out.is_file():
            return out
        candidates = sorted(
            list(self.paths.packages.glob(self.control.slug + "-v*.deb"))
            + list(self.paths.packages.glob(self.control.package_id + "_*.deb")),
            key=lambda p: p.stat().st_mtime,
        )
        if not candidates:
            raise SystemExit(
                "error: no package in " + rel(self.paths.packages) + ": run without --no-build."
            )
        return candidates[-1]


class Devices:
    """Which iPhones usbmuxd can see, and which one a run means."""

    @staticmethod
    def devices():
        """Slice by the header's column positions: the State column carries
        spaces ('available (paired)'), so splitting on whitespace breaks."""
        try:
            raw = subprocess.run(["xcrun", "devicectl", "list", "devices"],
                                 capture_output=True, text=True, check=False).stdout
        except FileNotFoundError:
            return []
        lines = raw.splitlines()
        header_idx = next((i for i, ln in enumerate(lines)
                           if "Identifier" in ln and "State" in ln), None)
        if header_idx is None:
            return []
        header = lines[header_idx]
        columns = ["Name", "Hostname", "Identifier", "State", "Model", "Reality"]
        starts = [header.index(c) for c in columns]

        found = []
        for ln in lines[header_idx + 1:]:
            if not ln.strip() or set(ln.strip()) <= {"-", " "}:
                continue
            fields = {}
            for i, col in enumerate(columns):
                end = starts[i + 1] if i + 1 < len(starts) else None
                fields[col] = ln[starts[i]:end].strip()
            m = UDID_RE.search(fields["Identifier"])
            if not m or "simul" in fields["Reality"].lower():
                continue  # never a simulator: this pushes an IPA to a phone
            found.append({"name": fields["Name"], "udid": m.group(0),
                          "state": fields["State"], "model": fields["Model"]})
        return found

    @classmethod
    def select_udid(cls, override=""):
        if override:
            return override
        Log.info("Looking for connected devices...")
        found = cls.devices()
        if not found:
            raise SystemExit(
                "error: no device found. Plug in and unlock the iPhone, trust this "
                "computer, then rerun (or pass -u <UDID>)."
            )
        if len(found) == 1:
            Log.info("Only one device: selecting " + (found[0]["model"] or found[0]["udid"]))
            return found[0]["udid"]

        print()
        print("[*] Available devices\n")
        for i, d in enumerate(found, 1):
            print("      %d. %-28s [%s]  %s" % (i, d["model"] or d["name"], d["state"], d["udid"]))
        print()
        if not sys.stdin.isatty():
            raise SystemExit("error: several devices: pass -u <UDID> to choose.")
        while True:
            choice = input("Select a device [1-%d]: " % len(found)).strip()
            if choice.isdigit() and 1 <= int(choice) <= len(found):
                return found[int(choice) - 1]["udid"]
            Log.warn("Invalid choice, try again.")


class BridgeVerifier:
    """Forwards the bridge's port range over usbmuxd and talks to it, so a run
    ends with proof the bridge answers rather than a hopeful 'installed'.

    The socket protocol, the port scan and the iproxy plumbing are all the MCP
    server's, imported at the top of this file. They were written twice once,
    here and in JavaScript, and the two drifted.
    """

    def __init__(self, udid):
        self.udid = udid

    def __enter__(self):
        set_udid(self.udid)
        try:
            ensure_transport()
        except TransportError as error:
            raise SystemExit("error: " + str(error)) from error
        return self

    def __exit__(self, *_):
        stop_transport()

    @staticmethod
    def request(port, cmd, args=None, timeout=20.0):
        return bridge_call(port, cmd, args, timeout=timeout)

    def discover(self):
        """(port, info) per app, as the rest of this file expects it."""
        return [(app["port"], app) for app in bridge_discover(fresh=True)]

    def verify(self, expect_bundle_id=None):
        """Returns True when a bridge answered (and matched, if asked)."""
        Log.section()
        Log.info("Looking for a bridge on ports %d-%d over USB..."
                 % (PORT_FIRST, PORT_FIRST + PORT_COUNT - 1))
        found = self.discover()
        if not found:
            Log.error("No bridge answered.")
            print("    The app has to be in the FOREGROUND: iOS suspends background")
            print("    apps within seconds, which closes the socket.")
            print("    Check the device log for '[FLEXBridge]':")
            print("      idevicesyslog -u " + self.udid + " | grep FLEXBridge")
            return False

        for port, info in found:
            Log.ok("port %d  %s  (%s, iOS %s, %d commands)" % (
                port, info.get("bundleIdentifier", "?"), info.get("deviceModel", "?"),
                info.get("systemVersion", "?"), len(info.get("commands") or []),
            ))

        port, info = found[0]
        if expect_bundle_id and not any(i.get("bundleIdentifier") == expect_bundle_id
                                        for _, i in found):
            Log.warn("None of those is " + expect_bundle_id + ": is it in the foreground?")
            return False
        if expect_bundle_id:
            port, info = next((p, i) for p, i in found
                              if i.get("bundleIdentifier") == expect_bundle_id)

        # Exercise the parts an agent leans on most, so a pass means usable.
        try:
            tree = self.request(port, "hierarchy", {"depth": 30})
            count = 0
            stack = list(tree.get("roots") or [])
            while stack:
                node = stack.pop()
                count += 1
                stack.extend(node.get("subviews") or [])
            Log.ok("hierarchy: %d views in %d window(s)" % (count, len(tree.get("roots") or [])))

            controllers = self.request(port, "view_controllers")
            Log.ok("top view controller: " + str(controllers.get("topViewController")))

            shot = self.request(port, "screenshot", {"max_dimension": 400}, timeout=30)
            Log.ok("screenshot: %dx%d %s, %d bytes"
                   % (shot["width"], shot["height"], shot["format"], shot["bytes"]))
        except (BridgeError, TransportError, KeyError) as error:
            Log.error("The bridge answered 'info' but a real command failed: " + str(error))
            return False

        Log.section()
        Log.ok("Bridge verified on port %d. Point the MCP server at it:" % port)
        print("      claude mcp add flex-ui -- uv run --directory %s python src/main.py"
              % (ROOT / "mcp"))
        return True


class McpRegistrar:
    """Register the MCP server with the clients that will drive it.

    Both clients read a JSON file, so that is the one mechanism here: `claude mcp
    add` reaches Claude Code only, and the desktop app would still need this.
    """

    NAME = "flex-ui"
    CLIENTS = (
        ("Claude Code", Path.home() / ".claude.json"),
        ("Claude Desktop",
         Path.home() / "Library" / "Application Support" / "Claude"
         / "claude_desktop_config.json"),
    )

    @classmethod
    def environment(cls):
        """The desktop app is launched from Finder and inherits no shell PATH, so
        the one binary the USB path cannot do without is named outright."""
        iproxy = shutil.which("iproxy")
        return {"FLEX_MCP_IPROXY": iproxy} if iproxy else {}

    @classmethod
    def argv(cls):
        return [shutil.which("uv") or "uv", "run", "--directory", str(ROOT / "mcp"),
                "python", "src/main.py"]

    @classmethod
    def entry(cls):
        argv = cls.argv()
        # Annotated, because a checker infers dict[str, str | list[str]] from
        # these two keys and then refuses the env mapping below.
        server: dict[str, object] = {"command": argv[0], "args": argv[1:]}
        environment = cls.environment()
        if environment:
            server["env"] = environment
        return server

    @classmethod
    def sync(cls):
        """`uv sync` first: the first client to launch an unsynced server waits
        on a sync whose output it is not reading, which looks like a hang."""
        uv = shutil.which("uv")
        if not uv:
            raise SystemExit("error: uv is not installed. See https://docs.astral.sh/uv/")
        subprocess.run([uv, "sync"], cwd=str(ROOT / "mcp"), check=True)

    @classmethod
    def install(cls):
        Log.section()
        Log.info("Registering the MCP server with the Claude clients...")
        cls.sync()
        wanted = cls.entry()
        touched = 0
        for label, path in cls.CLIENTS:
            if not path.is_file():
                Log.info(label + ": not installed, skipping (" + str(path) + ")")
                continue
            try:
                config = json.loads(path.read_text(encoding="utf-8"))
            except ValueError as error:
                Log.error(label + ": " + str(path) + " is not valid JSON, leaving it alone "
                          "(" + str(error) + ")")
                continue
            servers = config.setdefault("mcpServers", {})
            # A per-project entry wins over the global one, so an old one left
            # there would quietly shadow what we just wrote.
            shadowed = [
                where for where, project in (config.get("projects") or {}).items()
                if cls.NAME in (project.get("mcpServers") or {})
            ]
            for where in shadowed:
                del config["projects"][where]["mcpServers"][cls.NAME]
            if servers.get(cls.NAME) == wanted and not shadowed:
                Log.ok(label + ": already registered")
                continue
            backup = path.with_name(path.name + ".bak-flexing")
            shutil.copy2(path, backup)
            servers[cls.NAME] = wanted
            path.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
            for where in shadowed:
                Log.warn(label + ": removed a project-scoped '" + cls.NAME
                         + "' that would have shadowed this one (" + where + ")")
            Log.ok(label + ": registered '" + cls.NAME + "' (backup at " + backup.name + ")")
            touched += 1
        if touched:
            Log.info("Restart the client to pick it up: a running one keeps its old server.")
        return cls.handshake()

    @classmethod
    def handshake(cls):
        """Launch it the way a client does and count the tools, so a broken venv
        or a wrong path is found now rather than at the next client restart."""
        argv = cls.argv()
        env = {"PATH": "/usr/bin:/bin", "HOME": str(Path.home()), **cls.environment()}
        proc = subprocess.Popen(
            argv, cwd="/", env=env, text=True,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        # Each is a PIPE above, so none is None. Held as locals because a
        # closure does not inherit that narrowing, and the two helpers below are
        # closures.
        assert proc.stdin and proc.stdout and proc.stderr
        stdin, stdout, stderr = proc.stdin, proc.stdout, proc.stderr
        # Drained in a thread: uv writes a sync to stderr, and an unread pipe
        # deadlocks the handshake that is waiting on stdout.
        noise = []
        threading.Thread(target=lambda: noise.extend(stderr), daemon=True).start()

        def send(message):
            stdin.write(json.dumps(message) + "\n")
            stdin.flush()

        def answer():
            line = stdout.readline()
            if not line.strip():
                raise _Silent("".join(noise).strip()[:300] or "(nothing)")
            return json.loads(line)

        try:
            send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
                  "params": {"protocolVersion": "2024-11-05", "capabilities": {},
                             "clientInfo": {"name": "build.py", "version": "1"}}})
            answer()
            send({"jsonrpc": "2.0", "method": "notifications/initialized", "params": {}})
            send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            tools = answer()["result"]["tools"]
        except _Silent as quiet:
            Log.error("The server did not answer. It said: " + str(quiet))
            return False
        finally:
            proc.terminate()
        Log.section()
        Log.ok("MCP server answers over stdio: %d tools." % len(tools))
        print("      " + " ".join(argv))
        return True


class ReleaseBuilder:
    """Everything a release needs, in packages/ and nothing else in there.

    The deb is what a jailbroken device installs; the two dylibs are what an IPA
    needs, and extracting them from the deb would mean a dpkg this machine does
    not have, so they are taken from the stage `make package` just wrote.
    """

    STAGE = (ROOT / ".theos" / "_" / "var" / "jb" / "Library" / "MobileSubstrate"
             / "DynamicLibraries")

    def __init__(self, paths):
        self.paths = paths
        self.builder = TweakBuilder(paths, debug=False)

    def build(self):
        deb = self.builder.build()
        artifacts = [deb, *self._dylibs(), *self._plists()]
        return [*artifacts, self._checksums(artifacts)]

    def _copy(self, pattern):
        out = []
        for found in sorted(self.STAGE.glob(pattern)):
            target = self.paths.packages / found.name
            shutil.copy2(found, target)
            out.append(target)
        if not out:
            raise SystemExit(
                "error: no " + pattern + " in " + rel(self.STAGE)
                + ": the stage is written by `make package`, so build without --no-build."
            )
        return out

    def _dylibs(self):
        return self._copy("*.dylib")

    def _plists(self):
        """The filter plists decide which processes get injected, so a hand
        injection without them loads the dylib into everything."""
        return self._copy("*.plist")

    def _checksums(self, artifacts):
        out = self.paths.packages / "SHA256SUMS"
        lines = []
        for path in sorted(artifacts, key=lambda p: p.name):
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            lines.append(digest + "  " + path.name)
        out.write_text("\n".join(lines) + "\n", encoding="utf-8")
        return out


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="build.py",
        description="Build the tweak and the MCP server, and verify the bridge.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""examples:
  ./build.py                              the deb, and uv sync for the server
  ./build.py --package-only               just the rootless deb
  ./build.py --release                    every release artifact, into packages/
  ./build.py --install-mcp                register the server with the clients
  ./build.py --verify-only -u <UDID>      ask a device about its bridge
""",
    )
    parser.add_argument("-u", "--udid", default="", help="target device UDID")
    parser.add_argument("--final", action="store_true", help="FINALPACKAGE=1 (no debug symbols)")
    parser.add_argument("--package-only", action="store_true", help="build the deb and stop")
    parser.add_argument("--release", action="store_true",
                        help="build every release artifact into packages/ and stop")
    parser.add_argument("--install-mcp", action="store_true",
                        help="uv sync, register the MCP server with the Claude clients, and stop")
    parser.add_argument("--verify-only", action="store_true", help="only verify the bridge")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)

    if args.install_mcp:
        return 0 if McpRegistrar.install() else 1

    paths = Paths()

    if args.verify_only:
        udid = Devices.select_udid(args.udid)
        with BridgeVerifier(udid) as verifier:
            return 0 if verifier.verify() else 1

    if args.release:
        Log.section()
        Log.info("Building the release artifacts...")
        artifacts = ReleaseBuilder(paths).build()
        Log.section()
        Log.ok("Release in " + rel(paths.packages) + ":")
        for path in artifacts:
            print("      %-44s %8.1f KiB" % (path.name, path.stat().st_size / 1024))
        return 0

    deb = TweakBuilder(paths, debug=not args.final).build()
    Log.info("Package: " + rel(deb))
    if args.package_only:
        return 0

    # The server's dependencies, but not its registration: writing to someone's
    # editor configuration is not something a bare `./build.py` should do.
    McpRegistrar.sync()
    Log.section()
    Log.ok("Tweak and server built. To register the server with your clients:")
    print("      ./build.py --install-mcp")
    return 0


if __name__ == "__main__":
    sys.exit(main())
