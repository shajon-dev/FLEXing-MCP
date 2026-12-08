# SPDX-License-Identifier: GPL-3.0-or-later
"""A FLEXBridge that answers on 47300 and nothing else.

One port, not sixteen, on purpose: the other fifteen refuse the connection, so
every test also exercises the port scan coping with mostly-silent ports. The
reply table matches the Node suite's, because the sizes are load-bearing:
`accessibility` is the reply that only fits compact, `defaults` the one that
fits no way at all.
"""

import json
import socket
import socketserver
import threading

from config import PORT_FIRST

PNG = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/"
    "q842iQAAAABJRU5ErkJggg=="
)

REPLIES: dict[str, object] = {
    "info": {
        # Unmistakable on purpose. This fixture binds the port the real scan
        # uses, so a live session's list_apps can reach it, and "com.test.app"
        # with pid 999 was plausible enough that a peer read it as a real device
        # and told its user an app had died.
        "bundleIdentifier": "dev.flexing-mcp.NOT-A-REAL-APP",
        "bundleName": "FLEXing-MCP test fixture, not a device",
        "fixture": True,
        "warning": "this is the test suite's fake bridge, not an app on a phone. "
        "A real scan reached it because pytest is running on this Mac.",
        "pid": 0,
        "systemVersion": "0.0",
        "deviceModel": "fixture",
        "port": PORT_FIRST,
        "remoteAccessEnabled": True,
        "commands": ["info", "hierarchy", "screenshot"],
    },
    # The directory SpringBoard hosts: it names itself and one app that is not
    # really there, so the scan is tested on a listing it cannot fully probe.
    "apps": {
        "apps": [
            {
                "bundleIdentifier": "dev.flexing-mcp.NOT-A-REAL-APP",
                "pid": 0,
                "port": PORT_FIRST,
                "directory": True,
            },
            {"bundleIdentifier": "dev.flexing-mcp.GONE", "pid": 1, "port": PORT_FIRST + 7},
        ],
        "directoryPort": PORT_FIRST,
    },
    "hierarchy": {
        "roots": [
            {
                "address": "0x1",
                "class": "UIWindow",
                "frame": {"x": 0, "y": 0, "width": 393, "height": 852},
                "subviews": [
                    {
                        "address": "0x2",
                        "class": "UILabel",
                        "text": "Hello",
                        "frame": {"x": 10, "y": 60, "width": 100, "height": 20},
                    }
                ],
            }
        ],
        "nodeBudgetLeft": 1998,
    },
    "screenshot": {"format": "png", "width": 1, "height": 1, "bytes": 70, "base64": PNG},
    "select": {
        "selected": {"address": "0x2", "class": "UIButton", "text": "Catalog"},
        "selectedIndexInStack": 2,
        "toolbarDescription": "UIButton: Catalog",
        "opened": "overlay",
        "stackAtPoint": [
            {"address": "0x1", "class": "UIWindow"},
            {"address": "0x2", "class": "UIButton"},
        ],
        "details": {
            "class": "UIButton",
            "properties": {"titleLabel": "Catalog"},
            "control": {"touchUpInsideActions": ["didTapCatalog"]},
        },
    },
    "classes": {"matches": ["UIButtonLabel", "UIButtonBarStackView"], "count": 2},
    # Deep and wide enough that indenting it would blow the 100 KB budget while
    # the compact form fits: the shape that used to come back as broken JSON.
    "accessibility": {
        "roots": [
            {
                "address": hex(i + 4096),
                "class": "UIAccessibilityElement",
                "label": f"row {i}",
                "traits": 1,
                "frame": {"x": 0, "y": i * 44, "width": 390, "height": 44},
            }
            for i in range(500)
        ]
    },
    "defaults": {"values": {f"key{i}": "x" * 40 for i in range(4000)}},
}


class FakeBridge:
    """Run it as a context manager; `seen_token` is what the last request carried."""

    def _refuse_to_share_the_port(self) -> None:
        """A live flex-ui server leaves iproxy listening on *:47300 over IPv6,
        and this fake binds 127.0.0.1 over IPv4. Both succeed, iproxy wins the
        traffic, and the suite then talks to a real phone while reporting a
        dozen unrelated failures. Refuse instead of answering a question nobody
        asked."""
        try:
            with socket.create_connection(("127.0.0.1", self.port), timeout=0.5):
                pass
        except OSError:
            return
        raise AssertionError(
            f"something already answers on 127.0.0.1:{self.port}, so this fake "
            "cannot be the thing under test. A running flex-ui server's iproxy "
            "is the usual cause: `pkill -f iproxy`, then run the tests again."
        )

    def __init__(self, port: int = PORT_FIRST):
        self.port = port
        self.seen_token: str | None = None
        #: The args of the last request per command, so a test can assert on what
        #: was actually put on the wire rather than only on what came back.
        self.seen_args: dict[str, dict] = {}
        self._server: socketserver.TCPServer | None = None

    def __enter__(self) -> "FakeBridge":
        self._refuse_to_share_the_port()
        owner = self

        class Handler(socketserver.StreamRequestHandler):
            def handle(self) -> None:
                buffer = b""
                while True:
                    chunk = self.rfile.read1(65536)
                    if not chunk:
                        return
                    buffer += chunk
                    while b"\n" in buffer:
                        line, buffer = buffer.split(b"\n", 1)
                        if not line.strip():
                            continue
                        # Decoded explicitly: the Node fake concatenated a Buffer
                        # onto a string and would have corrupted a multibyte
                        # character split across two reads.
                        self.wfile.write(owner._answer(json.loads(line.decode())))
                        self.wfile.flush()

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._server = Server(("127.0.0.1", self.port), Handler)
        threading.Thread(target=self._server.serve_forever, daemon=True).start()
        return self

    def _answer(self, request: dict) -> bytes:
        if request.get("token") is not None:
            self.seen_token = request["token"]
        cmd = request.get("cmd")
        if isinstance(cmd, str):
            self.seen_args[cmd] = request.get("args") or {}
        if cmd in REPLIES:
            reply = {"id": request.get("id"), "ok": True, "result": REPLIES[cmd]}
        else:
            reply = {"id": request.get("id"), "ok": False, "error": f"unknown command {cmd}"}
        return (json.dumps(reply) + "\n").encode()

    def __exit__(self, *_: object) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
