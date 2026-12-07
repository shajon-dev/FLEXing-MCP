# SPDX-License-Identifier: GPL-3.0-or-later
"""Which apps have a bridge, on which device, and which one a tool means."""

import threading
import time
from concurrent.futures import ThreadPoolExecutor

import store
from bridge.client import call
from bridge.transport import ensure_transport
from config import PORT_COUNT, config
from errors import BridgeError

#: Long enough that a burst of tool calls scans once, short enough that bringing
#: another app to the foreground shows up without anyone asking for a rescan.
_CACHE_TTL = 3.0

_lock = threading.Lock()
_cache: tuple[float, list[dict]] = (0.0, [])


def discover(fresh: bool = False) -> list[dict]:
    """Probe every forwarded port; each app that loaded FLEX holds one."""
    global _cache
    if not fresh:
        at, apps = _cache
        if time.monotonic() - at < _CACHE_TTL:
            return apps

    targets = [
        (slot, slot["first"] + offset)
        for slot in ensure_transport(rescan=fresh)
        for offset in range(PORT_COUNT)
    ]

    # In parallel, because a block where 15 of 16 ports are usually silent is
    # otherwise 15 timeouts in series on every call that needs an app.
    with ThreadPoolExecutor(max_workers=len(targets)) as pool:
        found = list(pool.map(_probe, targets))

    apps = [app for app in found if app is not None]
    with _lock:
        _cache = (time.monotonic(), apps)
    return apps


def _probe(target: tuple[dict, int]) -> dict | None:
    slot, port = target
    try:
        info = call(port, "info", {}, timeout=1.5)
    except Exception:
        return None  # silent port, refused connection, wrong protocol: all the same here
    if not isinstance(info, dict):
        return None
    # The app reports its own port, which is the device's, not the Mac's: the
    # one a tool can connect to is ours, so it wins.
    found = {**info, "port": port}
    if slot["udid"]:
        found["udid"] = slot["udid"]
        store.remember(slot["udid"], info)
    return found


def forget() -> None:
    global _cache
    with _lock:
        _cache = (0.0, [])


def devices() -> list[dict]:
    """The devices being forwarded, for a reply that has to explain the scan."""
    return [
        {
            "udid": slot["udid"],
            "ports": f"{slot['first']}-{slot['first'] + PORT_COUNT - 1}",
            # From the store, so a phone with nothing in the foreground is still
            # named rather than being a bare UDID.
            **store.recall(slot["udid"] or ""),
            **({"error": slot["error"]} if slot["error"] else {}),
        }
        for slot in ensure_transport()
    ]


def scanned() -> str:
    """Every local port the last scan covered, as one string."""
    slots = ensure_transport()
    if not slots:
        return "none"
    first = min(slot["first"] for slot in slots)
    last = max(slot["first"] for slot in slots) + PORT_COUNT - 1
    return f"{first}-{last}"


def _label(app: dict) -> str:
    # hardware first: it is the one field iOS does not generalise away from a
    # sandboxed app, so it is what actually distinguishes two phones.
    where = app.get("hardware") or app.get("deviceName") or app.get("udid")
    bundle = app.get("bundleIdentifier")
    return f"{bundle} (port {app['port']}{f', {where}' if where else ''})"


def _nothing_found() -> BridgeError:
    settings = config()
    if settings["mode"] == "wifi":
        return BridgeError(
            f"No bridge answered on {settings['host']}:{scanned()}. Is the app in the "
            "foreground, and was enable_wifi run over USB first?"
        )
    return BridgeError(
        f"No bridge answered over USB on ports {scanned()}. Check that the device is "
        "connected and unlocked, that the app has FLEXing injected, and, most "
        "often, that the app is in the FOREGROUND: iOS suspends background "
        "apps, which closes the socket."
    )


def resolve(hint: str | int | None = None) -> dict:
    """`hint` may be a port, a bundle id, part of either, an app name or a UDID.
    With no hint we only guess when there is nothing to guess between."""
    apps = discover()
    if not apps:
        raise _nothing_found()

    listing = ", ".join(f"{a.get('bundleIdentifier')} (port {a['port']})" for a in apps)

    if hint is None or hint == "":
        if len(apps) == 1:
            return apps[0]
        raise BridgeError(f"{len(apps)} apps have a bridge; pass app= one of: {listing}")

    needle = str(hint).lower()
    # `bundle@udid` names one app on one device and keeps naming it after a
    # relaunch, which a port does not: the bridge takes the first free one each
    # time it binds.
    if "@" in needle:
        bundle, _, device = needle.partition("@")
        matches = [
            app
            for app in apps
            if _matches(app, bundle) and device in (app.get("udid") or "").lower()
        ]
    else:
        matches = [app for app in apps if _matches(app, needle)]
    if len(matches) == 1:
        return matches[0]
    if matches:
        # The same app on two phones: only the port tells them apart, so say so
        # rather than picking whichever device answered first.
        ports = ", ".join(
            f"{app['port']} ({app.get('hardware') or app.get('udid') or '?'})" for app in matches
        )
        raise BridgeError(
            f'"{hint}" matches {len(matches)} apps. Pass app= one of these ports: {ports}'
        )
    raise BridgeError(f'No app matching "{hint}". Available: {listing}')


def _matches(app: dict, needle: str) -> bool:
    bundle = (app.get("bundleIdentifier") or "").lower()
    name = (app.get("bundleName") or "").lower()
    udid = (app.get("udid") or "").lower()
    if str(app["port"]) == needle or bundle == needle or udid == needle:
        return True
    return needle in bundle or needle in name or (len(needle) >= 8 and needle in udid)
