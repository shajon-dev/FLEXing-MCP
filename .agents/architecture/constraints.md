# Constraints worth knowing

These cost real debugging time. Do not undo them. Everything here is about code
running **inside** the app; the Mac side is in
[`../mcp/multi-device.md`](../mcp/multi-device.md).

- **`nw_listener` cannot be used.** In a sandboxed app without the
  local-network entitlement, NECP blocks every interface, loopback included.
  The bridge binds a plain BSD socket to `in6addr_any`, which has no such
  policy layer. This is not legacy code to modernise.
- **Swift `fatalError` and preconditions compile to `brk`**, which raises
  SIGTRAP and cannot be caught by `@try`/`@catch`. Reading an arbitrary
  property can therefore kill the app. Foreign-category getters are skipped and
  each read runs under a `sigsetjmp`/`siglongjmp` guard.
- **`UIView.window` is nil on a `UIWindow` itself.** A filter that only checks
  `candidate.window` misses the windows. `FLEXBridgeIsDebuggerView` takes any
  view and resolves a window to itself.
- **`presentedViewController` stays set during an animated dismissal.**
  `isBeingDismissed` is the honest test for "already gone".
- **A window read through a property getter is retained and autoreleased**, so
  it outlives `self.window = nil` until the pool drains. The preview overlay is
  torn down inside an `@autoreleasepool` so it is gone before the next walk.
- **FLEX builds its hierarchy tree from `explorer.viewsAtTapPoint`** when that
  array is non-empty, and from `FLEXUtility.allWindows` otherwise. Filtering
  the reply is not enough; the array itself has to be filtered, or the
  debugger's own overlay shows up as a row on the phone.
- **The debugger must never appear in its own output.** No walk, hit stack or
  tree may report FLEX's explorer window or our preview overlay. A tap on the
  phone could still select them, so `FLEXBridgeExplorer()` registers
  `FLEXBridgeIsDebuggerView` with FLEX's own `setSkippedViewPredicate:`. It is
  registered there and not at load: setting it reaches for the explorer, which
  would build its window far too early.
- **`UIDevice.name` is not the device's name in a sandboxed app.** Since iOS 16
  it returns the generic model, so two phones look identical. `info` reports
  `hw.machine` as `hardware` for this reason.
