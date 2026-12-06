# SPDX-License-Identifier: GPL-3.0-or-later
"""The fake bridge and a live server speaking MCP over stdio.

Both are session-scoped: standing the server up costs an interpreter start, and
every check reads the same replies, so there is nothing for a fresh one to give.
"""

import json
import os
import subprocess
import sys
import threading
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest

from fake_bridge import FakeBridge

TOKEN = "s3cret"


class StdioClient:
    """Newline-delimited JSON-RPC 2.0 down a pipe: the MCP stdio transport.

    The checks run one after another, so a write followed by a read is enough
    and there is no need to match replies to requests by id.
    """

    def __init__(self, proc: subprocess.Popen):
        self.proc = proc
        self._id = 0
        self.stderr: list[str] = []
        threading.Thread(target=self._collect_stderr, daemon=True).start()

    def _collect_stderr(self) -> None:
        if self.proc.stderr is None:
            return
        for line in self.proc.stderr:
            self.stderr.append(line.rstrip())

    def notify(self, method: str, params: dict | None = None) -> None:
        self._write({"jsonrpc": "2.0", "method": method, "params": params or {}})

    def request(self, method: str, params: dict | None = None) -> dict:
        assert self.proc.stdout  # a PIPE, so never None
        self._id += 1
        self._write({"jsonrpc": "2.0", "id": self._id, "method": method, "params": params or {}})
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise AssertionError(
                    f"server closed while waiting for {method}; stderr:\n"
                    + "\n".join(self.stderr[-20:])
                )
            message = json.loads(line)
            if message.get("id") == self._id:
                return message

    def _write(self, message: dict) -> None:
        assert self.proc.stdin  # a PIPE, so never None
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()

    def call(self, name: str, arguments: dict | None = None) -> dict:
        """One tools/call, unwrapped to its result."""
        reply = self.request("tools/call", {"name": name, "arguments": arguments or {}})
        assert "result" in reply, f"{name} failed at the protocol level: {reply}"
        return reply["result"]

    @staticmethod
    def payload(result: dict) -> Any:
        """The JSON an agent would parse out of the first text block."""
        return json.loads(result["content"][0]["text"])


@pytest.fixture(scope="session")
def bridge() -> Iterator[FakeBridge]:
    with FakeBridge() as fake:
        yield fake


@pytest.fixture(scope="session")
def client(bridge: FakeBridge, tmp_path_factory: pytest.TempPathFactory) -> Iterator[StdioClient]:
    root = Path(__file__).resolve().parent.parent
    env = {
        **os.environ,
        # A host means Wi-Fi mode, so the run never shells out to iproxy and
        # never needs a device.
        "FLEX_MCP_HOST": "127.0.0.1",
        "FLEX_MCP_TOKEN": TOKEN,
        # Never the real one: that file is the user's record of which phone
        # owns which ports.
        "FLEX_MCP_STATE": str(tmp_path_factory.mktemp("state") / "devices.db"),
        "PYTHONUNBUFFERED": "1",
    }
    # Launched by path, the way the Claude config launches it, so this exercises
    # the real entry point rather than an import the test arranged.
    proc = subprocess.Popen(
        [sys.executable, str(root / "src" / "main.py")],
        cwd=root,
        env=env,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    rpc = StdioClient(proc)
    rpc.request(
        "initialize",
        {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "t", "version": "1"},
        },
    )
    rpc.notify("notifications/initialized")
    try:
        yield rpc
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()


@pytest.fixture(scope="session")
def tools(client: StdioClient) -> list[dict]:
    reply = client.request("tools/list", {})
    return reply["result"]["tools"]


@pytest.fixture(scope="session")
def by_name(tools: list[dict]) -> dict[str, dict]:
    return {tool["name"]: tool for tool in tools}
