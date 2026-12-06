# SPDX-License-Identifier: GPL-3.0-or-later
"""The bridge layer must not need the MCP SDK.

build.py reuses it with a bare `python3` and no venv, so an `import mcp`
anywhere under `bridge/`, or in `config`, `errors` or `store`, breaks the
build rather than the server, and would do it on someone else's machine rather
than here.
"""

import subprocess
import sys
from pathlib import Path

SRC = Path(__file__).resolve().parent.parent / "src"

#: Refuses the SDK the way a machine without it would, whichever interpreter
#: runs this. Pointing at a system python3 instead would make the test depend on
#: which one happens to be installed.
PROGRAM = """
import sys

class NoSDK:
    def find_module(self, name, path=None):
        return self.find_spec(name, path)
    def find_spec(self, name, path=None, target=None):
        if name == "mcp" or name.startswith(("mcp.", "mcp_types", "pydantic")):
            raise ImportError(f"{name} is not installed on this machine")
        return None

sys.meta_path.insert(0, NoSDK())

from bridge import call, discover, forget, resolve  # noqa: F401
from config import PORT_COUNT, PORT_FIRST, config, port_range  # noqa: F401
from errors import BridgeError, TransportError  # noqa: F401
import store  # noqa: F401

assert PORT_FIRST == 47300 and PORT_COUNT == 16
assert port_range() == "47300-47315"
assert store.MAX_SLOTS >= 2
print("ok")
"""


def test_bridge_layer_imports_without_the_sdk() -> None:
    done = subprocess.run(
        [sys.executable, "-c", PROGRAM],
        env={"PYTHONPATH": str(SRC), "PATH": "/usr/bin:/bin"},
        capture_output=True,
        text=True,
    )
    assert done.returncode == 0, done.stderr
    assert done.stdout.strip() == "ok"


def test_port_constants_match_the_header() -> None:
    """Three copies of these became two in the port. The C header is the last
    one that cannot be imported, so it is checked rather than trusted."""
    header = (SRC.parent.parent / "libflex" / "FLEXBridge.h").read_text()
    assert "FLEXBridgePortFirst 47300" in header
    assert "FLEXBridgePortCount 16" in header


def test_the_server_reports_the_tweak_version() -> None:
    """One version for the dylib and the server, so a reply can be matched to the
    build that produced it. `control` is the copy that counts, and pyproject
    carries none to drift against."""
    control = (SRC.parent.parent / "control").read_text(encoding="utf-8")
    expected = next(
        line.split(":", 1)[1].strip()
        for line in control.splitlines()
        if line.startswith("Version:")
    )

    done = subprocess.run(
        [sys.executable, "-c", "import main; print(main._version())"],
        env={"PYTHONPATH": str(SRC), "PATH": "/usr/bin:/bin"},
        capture_output=True,
        text=True,
    )
    assert done.returncode == 0, done.stderr
    assert done.stdout.strip() == expected

    pyproject = (SRC.parent / "pyproject.toml").read_text(encoding="utf-8")
    assert 'dynamic = ["version"]' in pyproject
    assert "\nversion = " not in pyproject, "a second copy of the version would drift"
