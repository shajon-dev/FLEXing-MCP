# SPDX-License-Identifier: GPL-3.0-or-later
"""Which apps have a bridge, on which device, and which one a tool means."""

import threading
import time
from concurrent.futures import ThreadPoolExecutor

import store
from bridge.client import call
from bridge.transport import ensure_transport
from config import PORT_COUNT, PORT_FIRST, config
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

    slots = ensure_transport(rescan=fresh)
    with ThreadPoolExecutor(max_workers=max(1, len(slots))) as pool:
        plans = list(pool.map(_ports, slots))
    targets = [
        (slot, port, known)
        for slot, ports in zip(slots, plans, strict=True)
        for port, known in ports
    ]

    # In parallel: a block where 15 of 16 ports are silent is otherwise 15
    # timeouts in series on every call that needs an app.
    with ThreadPoolExecutor(max_workers=max(1, len(targets))) as pool:
        found = list(pool.map(_probe, targets))

    apps = [app for app in found if app is not None]
    with _lock:
        _cache = (time.monotonic(), apps)
    return apps


def _ports(slot: dict) -> list[int]:
    """Which ports of this device's block are worth asking.

    The directory at the foot of the block is hosted by SpringBoard, so it
    answers whether or not any app does and it knows the port of everything that
    registered. Asking it replaces fifteen probes of silent ports, and an app
    whose main thread is busy stays listed instead of dropping out of the scan
    for a second and coming back. A device with nothing hosting the directory,
    which is any device without the tweak in SpringBoard, falls back to the
    whole block.
    """
    first = slot["first"]
    whole_block = [(first + offset, None) for offset in range(PORT_COUNT)]
    try:
        listing = call(first, "apps", {}, timeout=4.0)
    except BridgeError as exc:
        # It answered, and refused. A device reached over the network is remote
        # as far as the bridge is concerned, so without a token every port on it
        # refuses and the scan used to drop all sixteen without a word: the whole
        # phone looked absent when it was merely locked out.
        if "token" in exc.message:
            slot["needsToken"] = (
                "this device answered but needs a token: it is reached over the network, "
                "not the cable. Connect it by USB once and run enable_wifi"
            )
            return []
        return whole_block
    except Exception:
        return whole_block
    apps = listing.get("apps") if isinstance(listing, dict) else None
    if not isinstance(apps, list) or not apps:
        return whole_block
    # The directory reports device ports, which are the block's own numbering;
    # ours are offset by wherever this device's block starts. Each entry travels
    # with its port, so a port that does not answer can still be named.
    known = [
        (first + (int(app["port"]) - PORT_FIRST), app)
        for app in apps
        if isinstance(app, dict) and isinstance(app.get("port"), int)
    ]
    return known or whole_block


def _probe(target: tuple[dict, int, dict | None]) -> dict | None:
    slot, port, known = target
    try:
        info = _identify(port)
    except Exception:
        # A silent port, a refused connection and the wrong protocol are all the
        # same thing here. A port the directory named is not: something is there.
        return _asleep(slot, port, known)
    if not isinstance(info, dict):
        return None
    # The app reports its own port, which is the device's, not the Mac's: the
    # one a tool can connect to is ours, so it wins.
    found = {**info, "port": port}
    if slot["udid"]:
        found["udid"] = slot["udid"]
        store.remember(slot["udid"], info)
    return found


def _identify(port: int) -> object:
    """One attempt, deliberately.

    A registered port that does not answer is usually a suspended app, and on a
    phone with a few of those a retry is how a scan comes to take ten seconds.
    An app that is merely busy is kept in the listing by _asleep instead, which
    costs nothing.
    """
    return call(port, "info", {}, timeout=2.5)


def _asleep(slot: dict, port: int, known: dict | None) -> dict | None:
    """What to say about a port the directory named and nothing answered on.

    iOS suspends a background app and takes its socket with it, so a scan that
    dropped the port reported "no such app" for something the phone knows all
    about. Naming it is also what stops an app that is only busy from flickering
    in and out of consecutive scans.
    """
    if not known:
        return None
    return {
        "bundleIdentifier": known.get("bundleIdentifier"),
        "bundleName": known.get("bundleName"),
        "pid": known.get("pid"),
        "port": port,
        "answering": False,
        "note": "registered with the directory, but did not answer. iOS suspends a "
        "background app and its socket with it: bring it to the foreground.",
        **({"udid": slot["udid"]} if slot["udid"] else {}),
    }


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
            **({"shared": slot["shared"]} if slot.get("shared") else {}),
            **({"needsToken": slot["needsToken"]} if slot.get("needsToken") else {}),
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
    slots = ensure_transport()
    # One device wanting a token explains that device, not the silence: with
    # three phones attached this message named the token and left the reader to
    # guess about the other two.
    aside = [
        f"the device on {slot['first']}-{slot['first'] + PORT_COUNT - 1} "
        + (
            "needs a token: connect it by USB once and run enable_wifi"
            if slot.get("needsToken")
            else f"could not be forwarded: {slot['error']}"
        )
        for slot in slots
        if slot.get("needsToken") or slot.get("error")
    ]
    return BridgeError(
        f"No bridge answered over USB on ports {scanned()}. Check that the device is "
        "connected and unlocked, that the app has FLEXing injected, and, most "
        "often, that the app is in the FOREGROUND: iOS suspends background "
        "apps, which closes the socket." + ("" if not aside else " Also: " + "; ".join(aside))
    )


def resolve(hint: str | int | None = None) -> dict:
    """`hint` may be a port, a bundle id, part of either, an app name or a UDID.
    With no hint we only guess when there is nothing to guess between."""
    apps = discover()
    if not apps:
        raise _nothing_found()

    listing = ", ".join(f"{a.get('bundleIdentifier')} (port {a['port']})" for a in apps)

    if hint is None or hint == "":
        awake = [app for app in apps if app.get("answering") is not False]
        if len(apps) == 1:
            return _must_answer(apps[0])
        # One app actually answering is not a choice, whatever else is registered.
        if len(awake) == 1:
            return awake[0]
        raise BridgeError(f"{len(apps)} apps have a bridge; pass app= one of: {listing}")

    needle = str(hint).lower()
    # The separator is our own invention, so a client that hands it over as a
    # fullwidth at-sign must not be told there is no such app: reported from a
    # phone, where the wide form resolved to nothing while the app was listed.
    needle = needle.replace("\uff20", "@").replace("\ufe6b", "@")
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

    # An app's extensions share its bundle id as a prefix, and they register
    # too: com.facebook.Messenger also matches its NotificationServiceExtension,
    # read off a phone. A bundle id given in full means that app.
    wanted = needle.partition("@")[0]
    exact = [app for app in matches if (app.get("bundleIdentifier") or "").lower() == wanted]
    if exact:
        matches = exact

    if len(matches) == 1:
        return _must_answer(matches[0])
    # A registration left behind by an earlier launch is not a second app to
    # choose between: measured on a phone in a live call, the same bundle id was
    # listed twice, once sleeping on the port it used to hold and once answering
    # on the port it holds now.
    answering = [app for app in matches if app.get("answering") is not False]
    if len(answering) == 1:
        return answering[0]
    if matches:
        # The same app on two phones: a port or bundle@udid tells them apart, so
        # say so rather than picking whichever device answered first.
        where = ", ".join(
            f"{app['port']} ({app.get('hardware') or app.get('udid') or '?'}"
            f"{'' if app.get('answering') is not False else ', not answering'})"
            for app in matches
        )
        raise BridgeError(
            f'"{hint}" matches {len(matches)} apps. Pass app= one of these ports, '
            f"or bundle@udid: {where}"
        )
    raise BridgeError(f'No app matching "{hint}". Available: {listing}')


def _must_answer(app: dict) -> dict:
    """Refuse an app the directory knows but that is not answering.

    Letting a tool run against it would fail on the socket a moment later, with
    an error about the transport rather than the one thing to do about it.
    """
    if app.get("answering") is not False:
        return app
    raise BridgeError(
        f"{app.get('bundleIdentifier') or app['port']} is registered on port {app['port']} "
        "but is not answering. iOS suspends a background app and closes its socket: bring "
        "it to the foreground and try again"
    )


def _matches(app: dict, needle: str) -> bool:
    bundle = (app.get("bundleIdentifier") or "").lower()
    name = (app.get("bundleName") or "").lower()
    udid = (app.get("udid") or "").lower()
    if str(app["port"]) == needle or bundle == needle or udid == needle:
        return True
    return needle in bundle or needle in name or (len(needle) >= 8 and needle in udid)
