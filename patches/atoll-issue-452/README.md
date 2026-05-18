# Fix for Atoll issue #452 — Brightness HUD broken on macOS Tahoe 26.5

Two files need replacing in the Atoll Xcode project.

---

## File 1: `DynamicIsland/managers/SystemDisplayManager.swift`

**Problem:** `kIOMasterPortDefault` was deprecated in macOS 12 and removed in Tahoe 26.
When the IOKit call fails, brightness can't be read and the HUD silently shows 0 (or nothing).

**Change:** One line in `getStandardDisplayBrightness()`:

```diff
- let service = IOServiceGetMatchingService(kIOMasterPortDefault, IOServiceMatching("IODisplayConnect"))
+ let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayConnect"))
```

---

## File 2: `DynamicIsland/managers/SystemOSDManager.swift`

**Problem:** The process name `OSDUIHelper` and service name `com.apple.OSDUIHelper` are
hardcoded everywhere. macOS Tahoe 26+ may have renamed this helper. If `pgrep OSDUIHelper`
returns nothing, the native OSD is never suppressed and the custom HUD never appears.

**Change:** Added `discoverOSDHelperNames()` which queries `launchctl list` at first use to
find the real `com.apple.*osd*` service name, then caches it. All `pgrep` / `killall` /
`launchctl` calls now use that discovered name instead of the hardcoded string.

**To verify the fix is working**, open Console.app and filter by "Atoll OSD discovery" after
launching Atoll. You should see a log line like:

```
Atoll OSD discovery: process=OSDUIHelper service=com.apple.OSDUIHelper
```

If macOS Tahoe renamed the helper you will instead see the new name — and the fix will still
work because it adapts automatically.

---

## How to apply

1. In Finder, navigate to your local Atoll clone.
2. Replace both files:
   - `DynamicIsland/managers/SystemDisplayManager.swift`
   - `DynamicIsland/managers/SystemOSDManager.swift`
3. Build and run (⌘R) in Xcode.
4. Press a brightness key — the Atoll HUD should appear instead of the native macOS OSD.

---

## If the HUD still doesn't appear after these fixes

The CGEvent tap in `MediaKeyInterceptor` may also need attention. Add the following
immediately after both `CGEvent.tapCreate()` calls fail (look for the fallback from
`.cghidEventTap` to `.cgSessionEventTap`):

```swift
if tap == nil {
    NSLog("Atoll: CGEvent tap creation failed — check Accessibility permission in System Settings > Privacy & Security > Accessibility")
}
```

If you see this message in Console.app, open **System Settings → Privacy & Security →
Accessibility**, remove Atoll from the list, re-add it, then restart the app.
