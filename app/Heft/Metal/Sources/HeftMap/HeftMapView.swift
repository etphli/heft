import AppKit
import MetalKit

/// The Metal canvas. Translates mouse, trackpad, and keyboard input into controller calls
/// and exposes the map to accessibility clients.
final class HeftMapView: MTKView {
    weak var controller: MapController?
    private var dragStart: CGPoint?
    private var dragged = false
    private var tracking: NSTrackingArea?
    let captions = MapCaptions()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame: CGRect, device: MTLDevice?) {
        super.init(frame: frame, device: device)
        captions.frame = bounds
        captions.autoresizingMask = [.width, .height]
        captions.setAccessibilityElement(false)
        addSubview(captions)
        focusRingType = .exterior
        setAccessibilityElement(true)
        setAccessibilityRole(.layoutArea)
        setAccessibilityLabel("Disk map")
        setAccessibilityHelp("Arrow keys move between items. Return opens the item. Escape goes up a level.")
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        controller?.refreshTheme()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    /// Event location in view points with a top-left origin.
    private func topLeftPoint(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    // MARK: Mouse & trackpad

    override func mouseMoved(with event: NSEvent) { controller?.updateHover(at: topLeftPoint(event)) }
    override func mouseExited(with event: NSEvent) { controller?.updateHover(at: nil) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        dragStart = topLeftPoint(event)
        dragged = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let p = topLeftPoint(event)
        if !dragged, hypot(p.x - start.x, p.y - start.y) < 3 { return }
        dragged = true
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift) {
            controller?.pan(dx: event.deltaX, dy: -event.deltaY)
        } else {
            controller?.orbit(dx: event.deltaX, dy: event.deltaY)
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        guard !dragged else { return }
        controller?.activate(at: topLeftPoint(event))
    }

    override func otherMouseDragged(with event: NSEvent) { controller?.pan(dx: event.deltaX, dy: -event.deltaY) }

    override func scrollWheel(with event: NSEvent) {
        guard let controller else { return }
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            // Trackpad: two-finger scroll pans; with ⌥ it orbits.
            if event.modifierFlags.contains(.option) {
                controller.orbit(dx: -event.scrollingDeltaX, dy: -event.scrollingDeltaY)
            } else {
                controller.pan(dx: event.scrollingDeltaX, dy: -event.scrollingDeltaY)
            }
        } else {
            // Mouse wheel (or ⌘-scroll): zoom toward the cursor.
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.1
            controller.zoom(by: exp(delta), toward: topLeftPoint(event))
        }
    }

    override func magnify(with event: NSEvent) {
        controller?.zoom(by: 1 + event.magnification, toward: topLeftPoint(event))
    }

    override func rotate(with event: NSEvent) {
        controller?.orbit(dx: CGFloat(-event.rotation) * 4, dy: 0)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.contextMenu(at: topLeftPoint(event))
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard let c = controller else { return super.keyDown(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let option = flags.contains(.option), shift = flags.contains(.shift), command = flags.contains(.command)
        let step: CGFloat = 24

        switch event.specialKey {
        case .leftArrow?:
            if option { c.orbit(dx: -step, dy: 0) } else if shift { c.pan(dx: step, dy: 0) } else { c.moveSelection(.left) }
        case .rightArrow?:
            if option { c.orbit(dx: step, dy: 0) } else if shift { c.pan(dx: -step, dy: 0) } else { c.moveSelection(.right) }
        case .upArrow?:
            if command { c.navigateUp() }
            else if option { c.orbit(dx: 0, dy: step) } else if shift { c.pan(dx: 0, dy: -step) } else { c.moveSelection(.up) }
        case .downArrow?:
            if command { c.activateSelection() }
            else if option { c.orbit(dx: 0, dy: -step) } else if shift { c.pan(dx: 0, dy: step) } else { c.moveSelection(.down) }
        case .tab? where !shift: window?.selectNextKeyView(self)
        case .tab?, .backTab?: window?.selectPreviousKeyView(self)
        case .home?: c.selectLargest()
        case .carriageReturn?, .enter?, .newline?: c.activateSelection()
        case .delete?, .deleteForward?: c.navigateUp()
        case .f10? where shift: showKeyboardContextMenu()
        default:
            switch event.charactersIgnoringModifiers {
            case "\u{1b}": c.navigateUp()
            case "+", "=": c.zoom(by: 1.25)
            case "-", "_": c.zoom(by: 0.8)
            case "0": c.resetCamera()
            case " ": c.activateSelection()
            default: super.keyDown(with: event)
            }
        }
    }

    override func cancelOperation(_ sender: Any?) { controller?.navigateUp() }

    private func showKeyboardContextMenu() {
        guard let c = controller, let menu = c.contextMenu(at: nil), let i = c.state.selectedIndex else { return }
        let frame = c.screenFrame(of: i)
        let local = convert(window?.convertFromScreen(frame) ?? .zero, from: nil)
        menu.popUp(positioning: nil, at: CGPoint(x: local.midX, y: local.midY), in: self)
    }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? { controller?.accessibilityElements() }

    override func accessibilitySelectedChildren() -> [Any]? {
        guard let c = controller, let i = c.state.selectedIndex else { return [] }
        return [c.accessibilityElement(for: i)]
    }

    override var accessibilityFocusedUIElement: Any? {
        guard Thread.isMainThread else { return self }
        // The AppKit callback is synchronous. Keep the object on the calling thread
        // while reading the selection under its main-actor isolation.
        nonisolated(unsafe) var focused: MapAccessibilityElement?
        MainActor.assumeIsolated {
            if let c = controller, let i = c.state.selectedIndex {
                focused = c.accessibilityElement(for: i)
            }
        }
        return focused ?? self
    }

    override func accessibilityValue() -> Any? {
        guard let c = controller else { return nil }
        return "\(c.layout.count) items"
    }

    override func accessibilityPerformShowMenu() -> Bool {
        showKeyboardContextMenu()
        return true
    }
}

/// Folder labels share the canvas camera and leave all input with the Metal view.
final class MapCaptions: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        (superview as? HeftMapView)?.controller?.drawCaptions(in: bounds)
    }
}
