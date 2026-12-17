import AppKit
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit

/// One movable window: identity for matching, plus a thumbnail filled in asynchronously.
struct WinItem: Identifiable {
    let id: CGWindowID
    let appName: String
    let title: String
    let bundleID: String?
    let pid: pid_t
    let frame: CGRect          // global, top-left origin (ScreenCaptureKit coords)
    var image: CGImage?
    var displayName: String { title.isEmpty ? appName : title }
}

/// Lists on-screen windows, captures thumbnails (ScreenCaptureKit), and moves a chosen window to a
/// display via the Accessibility API (the same approach `WindowLayoutStore` uses to restore layouts).
@MainActor
enum WindowMover {
    /// On-screen, normal app windows (excluding our own), sorted by app then title. No thumbnails yet.
    /// Filters out desktop/wallpaper, the Dock, menu-bar/Control-Centre items, widgets and the Finder
    /// desktop: only real windows (layer 0) owned by regular foreground apps.
    static func listWindows() async -> [WinItem] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true) else { return [] }
        let own = Bundle.main.bundleIdentifier
        var items: [WinItem] = []
        for w in content.windows {
            guard w.isOnScreen, w.windowLayer == 0,                 // normal window layer only
                  let app = w.owningApplication, app.bundleIdentifier != own,
                  w.frame.width > 120, w.frame.height > 80,
                  // Only regular, dock-shown apps — excludes the Dock, Control Centre, Spotlight,
                  // Notification Centre, wallpaper/widget agents, etc.
                  NSRunningApplication(processIdentifier: app.processID)?.activationPolicy == .regular
            else { continue }
            items.append(WinItem(id: w.windowID, appName: app.applicationName,
                                 title: w.title ?? "", bundleID: app.bundleIdentifier,
                                 pid: app.processID, frame: w.frame, image: nil))
        }
        items.sort { ($0.appName.lowercased(), $0.title) < ($1.appName.lowercased(), $1.title) }
        return items
    }

    /// Capture a thumbnail per item (sequentially, so they can pop in progressively via `onEach`).
    static func fillThumbnails(_ items: [WinItem],
                               onEach: @MainActor @escaping (CGWindowID, CGImage?) -> Void) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true) else { return }
        var byID: [CGWindowID: SCWindow] = [:]
        for w in content.windows { byID[w.windowID] = w }
        for item in items {
            guard let scw = byID[item.id] else { onEach(item.id, nil); continue }
            let image = await captureImage(scw)
            onEach(item.id, image)
        }
    }

    private static func captureImage(_ window: SCWindow) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let cfg = SCStreamConfiguration()
        let maxDim: CGFloat = 480
        let aspect = window.frame.width / max(1, window.frame.height)
        if aspect >= 1 { cfg.width = Int(maxDim); cfg.height = max(1, Int(maxDim / aspect)) }
        else { cfg.height = Int(maxDim); cfg.width = max(1, Int(maxDim * aspect)) }
        cfg.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
    }

    // MARK: Windows on a given display (window guard)

    /// Other apps' normal windows whose centre is on `displayID` — on-screen ones, plus full-screen
    /// windows there even when their Space isn't showing (they exactly fill the display).
    /// Synchronous (CGWindowList), so it's cheap enough to poll.
    static func windowsOnDisplay(_ displayID: CGDirectDisplayID) -> [WinItem] {
        let bounds = CGDisplayBounds(displayID)
        let own = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        var items: [WinItem] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  (w[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0.01,
                  let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular
            else { continue }
            let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            guard frame.width > 120, frame.height > 80,
                  bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
            let onScreen = w[kCGWindowIsOnscreen as String] as? Bool ?? false
            let fillsDisplay = abs(frame.width - bounds.width) < 2 && abs(frame.height - bounds.height) < 2
            guard onScreen || fillsDisplay else { continue }
            items.append(WinItem(id: id, appName: app.localizedName ?? "App",
                                 title: w[kCGWindowName as String] as? String ?? "",
                                 bundleID: app.bundleIdentifier, pid: pid, frame: frame, image: nil))
        }
        return items
    }

    /// Take `item`'s window out of macOS full screen (via the AXFullScreen attribute).
    /// Returns true if it was full screen and the request was accepted.
    static func exitFullScreen(_ item: WinItem) -> Bool {
        let axApp = AXUIElementCreateApplication(item.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], let win = bestMatch(windows, item: item) else { return false }
        var fs: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fs) == .success,
              (fs as? Bool) == true else { return false }
        return AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse) == .success
    }

    // MARK: Move

    /// Move `item`'s window to `displayID`. When `fill`, also resize it to fill that display.
    /// Returns false if the AX window couldn't be found or set.
    @discardableResult
    static func move(_ item: WinItem, toDisplay displayID: CGDirectDisplayID, fill: Bool) -> Bool {
        let bounds = CGDisplayBounds(displayID)
        let axApp = AXUIElementCreateApplication(item.pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement], let win = bestMatch(windows, item: item) else {
            return false
        }
        // Move onto the target first (so a resize clamps relative to the right screen).
        var origin = bounds.origin
        let movedPos = setAX(win, kAXPositionAttribute, .cgPoint, &origin)
        if fill {
            var size = bounds.size
            setAX(win, kAXSizeAttribute, .cgSize, &size)
        }
        // Centre on the target screen using the window's ACTUAL final size — fill may be clamped to a
        // window's max size, and reposition-only keeps its size, so centre handles every case.
        let actual = axFrame(win).size
        var centred = CGPoint(x: bounds.origin.x + max(0, (bounds.width - actual.width) / 2),
                              y: bounds.origin.y + max(0, (bounds.height - actual.height) / 2))
        setAX(win, kAXPositionAttribute, .cgPoint, &centred)
        // Bring the window to the front of the target screen and focus its app, so it's visible
        // regardless of whether it could be resized (fixed-size windows otherwise stayed buried).
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
        NSRunningApplication(processIdentifier: item.pid)?.activate()
        return movedPos
    }

    /// Pick the AX window for `item`: prefer an exact title match, then the nearest frame.
    private static func bestMatch(_ windows: [AXUIElement], item: WinItem) -> AXUIElement? {
        let titled = item.title.isEmpty ? [] : windows.filter { axTitle($0) == item.title }
        let pool = titled.isEmpty ? windows : titled
        return pool.min { frameDistance(axFrame($0), item.frame) < frameDistance(axFrame($1), item.frame) }
    }

    private static func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let dx = a.minX - b.minX, dy = a.minY - b.minY
        return dx * dx + dy * dy
    }

    private static func axTitle(_ window: AXUIElement) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value)
        return (value as? String) ?? ""
    }

    private static func axFrame(_ window: AXUIElement) -> CGRect {
        var pv: CFTypeRef?, sv: CFTypeRef?
        var origin = CGPoint.zero, size = CGSize.zero
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pv) == .success {
            AXValueGetValue(pv as! AXValue, .cgPoint, &origin)
        }
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sv) == .success {
            AXValueGetValue(sv as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: origin, size: size)
    }

    @discardableResult
    private static func setAX<T>(_ window: AXUIElement, _ attribute: String,
                                 _ type: AXValueType, _ value: inout T) -> Bool {
        guard let axValue = AXValueCreate(type, &value) else { return false }
        return AXUIElementSetAttributeValue(window, attribute as CFString, axValue) == .success
    }
}
