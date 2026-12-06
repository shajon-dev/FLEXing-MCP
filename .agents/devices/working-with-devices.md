# Working with devices

- The bridge answers only while the app is in the **foreground**. Every install
  restarts the app, which drops the listener until it is reopened. This is the
  single most common reason a scan finds nothing.
- Pick the install path from the device, not from the request. A `.deb` needs a
  jailbreak; a signed IPA is bound to the one device its profile covers.
- FLEX's explorer window claims touches. A `tap` sent while it is on screen
  reaches the explorer, not the app: hide it first.
- Never name a scratch file after a standard library module. An `inspect.py` on
  `sys.path` breaks imports with no useful traceback.
- Keep device automation to a minimum, and prefer one command that answers over
  a loop of taps.
- Several phones at once is its own subject: see
  [`../mcp/multi-device.md`](../mcp/multi-device.md).
