import AppKit

/// Main window. A transparent titlebar makes AppKit ignore double-clicks on
/// it, so the window performs the system's titlebar double-click action itself.
final class MTermWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, event.clickCount == 2,
           isTitlebarBackground(event.locationInWindow) {
            performTitlebarDoubleClickAction()
            return
        }
        super.sendEvent(event)
    }

    /// The titlebar band, excluding the traffic lights and accessory views.
    private func isTitlebarBackground(_ point: NSPoint) -> Bool {
        guard point.y >= contentLayoutRect.maxY,
              let hit = contentView?.superview?.hitTest(point) else { return false }
        if hit is NSControl { return false }
        return !titlebarAccessoryViewControllers.contains { hit.isDescendant(of: $0.view) }
    }

    /// Follows System Settings › Desktop & Dock › "Double-click a window's
    /// title bar to"; zoom when unset, as AppKit does.
    private func performTitlebarDoubleClickAction() {
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": performMiniaturize(nil)
        case "None": break
        default: performZoom(nil)
        }
    }
}
