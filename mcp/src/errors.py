# SPDX-License-Identifier: GPL-3.0-or-later
"""The two failure kinds, kept apart because callers act on the difference.

Standard library only. build.py imports this without a venv.
"""


class BridgeError(Exception):
    """The bridge answered, and refused: ok:false with a reason, or discovery
    and resolution found nothing. The app is alive and talking."""

    def __init__(self, message: str, port: int | None = None, cmd: str | None = None):
        super().__init__(message)
        self.message = message
        self.port = port
        self.cmd = cmd


class TransportError(Exception):
    """Nothing answered: the socket, iproxy, or an unparseable reply. Says
    nothing about whether the command would have worked."""

    def __init__(self, message: str, timed_out: bool = False):
        super().__init__(message)
        self.message = message
        #: A deadline passed, as opposed to nothing being there. The difference
        #: decides whether trying again can help.
        self.timed_out = timed_out
