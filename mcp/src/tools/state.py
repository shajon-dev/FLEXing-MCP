# SPDX-License-Identifier: GPL-3.0-or-later
"""What the app has stored, sent and logged."""

from typing import Annotated, Literal

from mcp.server import MCPServer
from pydantic import Field

from format import text
from params import App, Value
from tools._base import Reply, ask, guarded

SLOW = 30.0


def register(mcp: MCPServer) -> None:
    @mcp.tool()
    @guarded
    def user_defaults(
        action: Annotated[
            Literal["all", "get", "set", "remove"] | None,
            Field(description="Default all."),
        ] = None,
        key: Annotated[str | None, Field(description="For get, set and remove.")] = None,
        contains: Annotated[
            str | None,
            Field(
                description=(
                    "With action=all, keep only the entries whose key or value contains "
                    "this, case ignored. The quickest way to find a feature flag or a "
                    "stale cached setting."
                )
            ),
        ] = None,
        value: Value = None,
        app: App = None,
    ) -> Reply:
        """Read or write the app's NSUserDefaults. With no arguments you get every key and value, which is usually how a feature flag or a stale cached setting turns up."""  # noqa: E501
        return text(ask(app, "defaults", action=action, key=key, contains=contains, value=value))

    @mcp.tool()
    @guarded
    def browse_files(
        path: Annotated[
            str | None,
            Field(description="Absolute path. Default the app's home directory."),
        ] = None,
        find: Annotated[
            str | None,
            Field(
                description=(
                    "Search the whole subtree under `path` for files whose name contains "
                    "this, case ignored, instead of listing one directory. One call "
                    "instead of walking the sandbox a directory at a time."
                )
            ),
        ] = None,
        limit: Annotated[
            int | None, Field(description="Maximum results for find. Default 100.")
        ] = None,
        max_bytes: Annotated[int | None, Field(description="For read. Default 262144.")] = None,
        offset: Annotated[
            int | None,
            Field(
                description=(
                    "For read: where to start, in bytes. Negative counts back from the "
                    "end, which is how to reach the tail of a log that is still being "
                    "written -- by the time you could work an offset out from `size`, "
                    "the size has moved. Default 0, the start."
                )
            ),
        ] = None,
        app: App = None,
    ) -> Reply:
        """List a directory or read a file inside the app's sandbox, starting at its home directory; which of the two happens follows from what the path is. Text comes back as text, anything else as base64. For looking at the Core Data store, a plist, a downloaded JSON cache or a crash breadcrumb file. With `find` and no `path`, the app's shared App Group containers are searched as well as the home directory: a tweak's own log usually lives in one of those, and a search that skips them reports nothing for a file that is being written. The reply's `roots` says what was searched."""  # noqa: E501
        return text(
            ask(
                app,
                "files",
                timeout=SLOW,
                path=path,
                find=find,
                limit=limit,
                max_bytes=max_bytes,
                offset=offset,
            )
        )

    @mcp.tool()
    @guarded
    def network_log(
        enable: Annotated[bool | None, Field(description="Turn recording on.")] = None,
        contains: Annotated[
            str | None, Field(description="Keep only requests whose URL contains this.")
        ] = None,
        method: Annotated[
            str | None, Field(description="Keep only this HTTP method, e.g. POST.")
        ] = None,
        status: Annotated[
            int | None, Field(description="Keep only this response status, e.g. 500.")
        ] = None,
        bodies: Annotated[
            bool | None, Field(description="Include response bodies. Default false.")
        ] = None,
        limit: Annotated[int | None, Field(description="Default 25.")] = None,
        app: App = None,
    ) -> Reply:
        """The app's recent HTTP traffic as FLEX recorded it: method, URL, status, timing, headers and optionally bodies. Recording is OFF until you call this once with enable=true: then reproduce the traffic and call again."""  # noqa: E501
        return text(
            ask(
                app,
                "network_log",
                timeout=SLOW,
                enable=enable,
                contains=contains,
                method=method,
                status=status,
                bodies=bodies,
                limit=limit,
            )
        )

    @mcp.tool()
    @guarded
    def syslog(
        contains: Annotated[str | None, Field(description="Case-insensitive filter.")] = None,
        sender: Annotated[
            str | None,
            Field(description="Case-insensitive filter on the logging image, e.g. a dylib name."),
        ] = None,
        limit: Annotated[int | None, Field(description="Default 100.")] = None,
        app: App = None,
    ) -> Reply:
        """Recent os_log output from inside the app, newest last, with the sender of each line. The first call starts the stream, so reproduce the problem and call again. Two limits worth knowing before you conclude nothing was logged: an os_log argument the subsystem has not marked public arrives as `<private>`, and subsystem and category are not carried at all, so you cannot filter on them. When nothing matches, the reply's `senders` lists what is in the buffer."""  # noqa: E501
        return text(ask(app, "syslog", contains=contains, sender=sender, limit=limit))
