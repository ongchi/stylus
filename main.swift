import Cocoa
import ApplicationServices
import CoreGraphics
import Foundation

// Private MultitouchSupport declarations.
// ponytail: only the fields this spike uses are declared.
struct MTPoint {
    var x: Float
    var y: Float
}

// position + velocity pair, as MultitouchSupport reports it.
struct MTReadout {
    var position: MTPoint
    var velocity: MTPoint
}

struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerId: Int32
    var handId: Int32
    var normalized: MTReadout
    var size: Float          // contact size — our pressure proxy
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absolute: MTReadout
    var zero2a: Int32
    var zero2b: Int32
    var zDensity: Float
}

typealias MTDeviceRef = OpaquePointer
typealias MTContactCallback = @convention(c) (UnsafeMutableRawPointer, UnsafeRawPointer, Int32, Double, Int32) -> Void

@_silgen_name("MTDeviceCreateDefault")
func MTDeviceCreateDefault() -> MTDeviceRef?

@_silgen_name("MTRegisterContactFrameCallback")
func MTRegisterContactFrameCallback(_ device: MTDeviceRef?, _ callback: MTContactCallback)

@_silgen_name("MTDeviceStart")
func MTDeviceStart(_ device: MTDeviceRef?, _ unknown: Int32) -> Int32

// MultitouchSupport touch states. Contact = makeTouch or touching.
private enum TouchState: Int32 {
    case notTracking = 0
    case startInRange = 1
    case hoverInRange = 2
    case makeTouch = 3
    case touching = 4
    case breakTouch = 5
    case lingerInRange = 6
    case outOfRange = 7
}

private struct TouchSample {
    let x: CGFloat
    let y: CGFloat
    let pressure: CGFloat
    let hasContact: Bool
    let touchingCount: Int   // raw fingers in contact, BEFORE palm rejection — used for gesture detection
    let centroid: CGPoint   // normalized centroid of accepted (fingertip) contacts
}

// ponytail: palm/accidental-touch rejection knob — a contact whose major axis exceeds this is treated as
// a palm/forearm and ignored. Hardware-specific; calibrate with STYLUS_TOUCHLOG=1 (logs size/major per
// contact) and set this between your fingertip and palm readings.
private let palmMajorAxisThreshold: Float = 12.0
private let touchLogEnabled = ProcessInfo.processInfo.environment["STYLUS_TOUCHLOG"] != nil

private func isTouching(_ state: Int32) -> Bool {
    state == TouchState.touching.rawValue || state == TouchState.makeTouch.rawValue
}

private var activeSpike: TrackpadTabletSpike?

private func multitouchCallback(_: UnsafeMutableRawPointer, _ touchesPointer: UnsafeRawPointer, _ count: Int32, _: Double, _: Int32) {
    guard let activeSpike else {
        return
    }

    guard count > 0 else {
        activeSpike.handleTouchFrame(sample: TouchSample(x: 0, y: 0, pressure: 0, hasContact: false, touchingCount: 0, centroid: .zero))
        return
    }

    let touches = touchesPointer.assumingMemoryBound(to: MTTouch.self)

    if touchLogEnabled {
        var states = ""
        for index in 0..<Int(count) {
            states += " [\(index)]state=\(touches[index].state)"
        }
        fputs("CALLBACK count=\(count) stride=\(MemoryLayout<MTTouch>.stride)\(states)\n", stderr)
    }

    var rawTouchingCount = 0
    var fingertipCount = 0
    var sumX: CGFloat = 0
    var sumY: CGFloat = 0
    var penPosition: CGPoint?
    var penSize: Float = 0

    for index in 0..<Int(count) {
        let touch = touches[index]
        guard isTouching(touch.state) else { continue }
        rawTouchingCount += 1   // counted regardless of palm rejection, so a 3-finger drag is always seen as 3
        // Centroid over ALL contacts (incl. palm-rejected) so the move-area drag stays smooth.
        sumX += CGFloat(touch.normalized.position.x)
        sumY += CGFloat(touch.normalized.position.y)

        let isPalm = touch.majorAxis > palmMajorAxisThreshold
        if touchLogEnabled {
            fputs("TOUCH size=\(String(format: "%.2f", touch.size)) major=\(String(format: "%.2f", touch.majorAxis)) \(isPalm ? "REJECT" : "ok")\n", stderr)
        }
        if isPalm { continue }   // accidental: palm / forearm / wide contact

        fingertipCount += 1
        if penPosition == nil {
            penPosition = CGPoint(x: CGFloat(touch.normalized.position.x), y: CGFloat(touch.normalized.position.y))
            penSize = touch.size   // ponytail: contact area as pressure proxy (no true force in this struct)
        }
    }

    if touchLogEnabled {
        fputs("FRAME raw=\(rawTouchingCount) fingertip=\(fingertipCount)\n", stderr)
    }

    let centroid = rawTouchingCount > 0
        ? CGPoint(x: sumX / CGFloat(rawTouchingCount), y: sumY / CGFloat(rawTouchingCount))
        : .zero
    let pen = penPosition ?? .zero
    let sample = TouchSample(
        x: pen.x,
        y: pen.y,
        pressure: CGFloat(penSize) * 0.5,
        hasContact: penPosition != nil,
        touchingCount: rawTouchingCount,
        centroid: centroid
    )
    activeSpike.handleTouchFrame(sample: sample)
}

// NSEvent tablet-point subtype, set on mouse events so apps read them as pen input. (proximity = 2)
private let tabletPointSubtype: Int64 = 1

// While pen mode is on, macOS "Three Finger Drag" still synthesizes plain left-mouse drags that would
// paint on the canvas. We swallow any left-mouse event that isn't carrying our tablet subtype.
private var penModeIsOn = false
private var mouseBlockTap: CFMachPort?

private func mouseBlockCallback(_: CGEventTapProxy, type: CGEventType, event: CGEvent, _: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = mouseBlockTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if penModeIsOn, event.getIntegerValueField(.mouseEventSubtype) != tabletPointSubtype {
        return nil   // OS-synthesized (three-finger / real-mouse) drag — drop it
    }
    return Unmanaged.passUnretained(event)
}

private func installMouseBlocker() {
    let mask = (1 << CGEventType.leftMouseDown.rawValue)
        | (1 << CGEventType.leftMouseDragged.rawValue)
        | (1 << CGEventType.leftMouseUp.rawValue)
    guard let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: CGEventMask(mask),
        callback: mouseBlockCallback,
        userInfo: nil
    ) else {
        fputs("Failed to create the event tap that blocks three-finger drag.\n", stderr)
        return
    }
    mouseBlockTap = tap
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
}

// ponytail: dim strength outside the draw area — tune to taste.
private let dimColor = NSColor.black.withAlphaComponent(0.6)

// Shared corner radius for the drawing-area cutout and the close button.
private let cornerRadius: CGFloat = 6

// ponytail: Force Touch trackpads are ~1.6:1; tune this knob if the mapping feels stretched.
private let trackpadAspect: CGFloat = 1.6

// Centered active region (top-left screen coordinates) matching the trackpad's aspect ratio.
private func computeDrawRect(screenSize: CGSize) -> CGRect {
    var height = screenSize.height * 0.7
    var width = height * trackpadAspect
    let maxWidth = screenSize.width * 0.9
    if width > maxWidth {
        width = maxWidth
        height = width / trackpadAspect
    }
    let x = (screenSize.width - width) / 2
    let y = (screenSize.height - height) / 2
    return CGRect(x: x, y: y, width: width, height: height)
}

// Convert a top-left-origin screen rect to Cocoa's bottom-left window coordinates.
private func cocoaRect(fromTopLeft rect: CGRect, screenHeight: CGFloat) -> CGRect {
    CGRect(x: rect.minX, y: screenHeight - rect.maxY, width: rect.width, height: rect.height)
}

// Run AppKit work on the main thread, immediately if already there.
private func runOnMain(_ work: @escaping () -> Void) {
    if Thread.isMainThread {
        work()
    } else {
        DispatchQueue.main.async(execute: work)
    }
}

// Full-screen, click-through window that dims everything except the drawing area.
private final class Overlay {
    private let window: NSWindow
    private let screenHeight: CGFloat

    init(screenFrame: CGRect, drawRectTopLeft: CGRect, buttonRectTopLeft: CGRect) {
        screenHeight = screenFrame.height
        window = NSWindow(contentRect: screenFrame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .screenSaver
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let view = DimView(frame: CGRect(origin: .zero, size: screenFrame.size))
        view.holeRect = cocoaRect(fromTopLeft: drawRectTopLeft, screenHeight: screenFrame.height)
        view.buttonRect = cocoaRect(fromTopLeft: buttonRectTopLeft, screenHeight: screenFrame.height)
        window.contentView = view
    }

    // The MultitouchSupport callback runs off the main thread; AppKit window/view calls must not.
    func setVisible(_ visible: Bool) {
        runOnMain {
            if visible {
                self.window.orderFrontRegardless()
            } else {
                self.window.orderOut(nil)
            }
        }
    }

    func update(drawRectTopLeft: CGRect, buttonRectTopLeft: CGRect) {
        runOnMain {
            guard let view = self.window.contentView as? DimView else {
                return
            }
            view.holeRect = cocoaRect(fromTopLeft: drawRectTopLeft, screenHeight: self.screenHeight)
            view.buttonRect = cocoaRect(fromTopLeft: buttonRectTopLeft, screenHeight: self.screenHeight)
            view.needsDisplay = true
        }
    }
}

private final class DimView: NSView {
    var holeRect: CGRect = .zero
    var buttonRect: CGRect = .zero

    // Rounded-rect hole whose top-left corner is carved into a rectangular pocket housing the close
    // button. Only the pocket's inner (bottom-right) corner is rounded; the rest of the pocket is square.
    private func makeHolePath() -> NSBezierPath {
        let cr = cornerRadius
        let r = holeRect
        let px = r.minX + buttonRect.width * 2     // pocket right edge: 2× button width
        let py = r.maxY - buttonRect.height * 1.5  // pocket bottom edge: 1.5× button height

        let path = NSBezierPath()
        path.move(to: CGPoint(x: px, y: r.maxY))
        path.line(to: CGPoint(x: r.maxX - cr, y: r.maxY))
        path.appendArc(withCenter: CGPoint(x: r.maxX - cr, y: r.maxY - cr), radius: cr, startAngle: 90, endAngle: 0, clockwise: true)
        path.line(to: CGPoint(x: r.maxX, y: r.minY + cr))
        path.appendArc(withCenter: CGPoint(x: r.maxX - cr, y: r.minY + cr), radius: cr, startAngle: 0, endAngle: -90, clockwise: true)
        path.line(to: CGPoint(x: r.minX + cr, y: r.minY))
        path.appendArc(withCenter: CGPoint(x: r.minX + cr, y: r.minY + cr), radius: cr, startAngle: -90, endAngle: -180, clockwise: true)
        // Up the left edge to the pocket's bottom, across, then the rounded inner corner up to the top.
        path.line(to: CGPoint(x: r.minX, y: py))
        path.line(to: CGPoint(x: px - cr, y: py))
        path.appendArc(withCenter: CGPoint(x: px - cr, y: py + cr), radius: cr, startAngle: -90, endAngle: 0, clockwise: false)
        path.line(to: CGPoint(x: px, y: r.maxY))
        path.close()
        return path
    }

    override func draw(_ dirtyRect: NSRect) {
        dimColor.setFill()
        bounds.fill()

        // Punch the drawing-area hole, its top-left corner carved into a rectangular pocket for the button.
        if let context = NSGraphicsContext.current {
            context.compositingOperation = .clear
            makeHolePath().fill()
            context.compositingOperation = .sourceOver
        }

        // Close button: a soft gray circle with a thin ×, seated in the drawing area's top-left corner.
        let circle = NSBezierPath(ovalIn: buttonRect.insetBy(dx: 1, dy: 1))
        NSColor(white: 0.82, alpha: 1).setFill()
        circle.fill()

        // Thin × centered in the button, drawn as two stroked diagonals.
        let inset = buttonRect.width * 0.34
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: buttonRect.minX + inset, y: buttonRect.minY + inset))
        cross.line(to: CGPoint(x: buttonRect.maxX - inset, y: buttonRect.maxY - inset))
        cross.move(to: CGPoint(x: buttonRect.minX + inset, y: buttonRect.maxY - inset))
        cross.line(to: CGPoint(x: buttonRect.maxX - inset, y: buttonRect.minY + inset))
        cross.lineWidth = 1.5
        cross.lineCapStyle = .round
        dimColor.setStroke()
        cross.stroke()

        // Shortcut hint, white, right-aligned just below the drawing area.
        let hint = "⌃⌥⌘P to toggle"
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 13),
        ]
        let hintSize = hint.size(withAttributes: hintAttrs)
        let hintOrigin = CGPoint(x: holeRect.maxX - hintSize.width, y: holeRect.minY - 8 - hintSize.height)
        hint.draw(at: hintOrigin, withAttributes: hintAttrs)
    }
}

private final class TabletBridge {
    private var drawRect: CGRect          // active region in top-left screen coordinates
    private var buttonRect: CGRect        // virtual close button, top-left screen coordinates
    private let screenSize: CGSize
    private let overlay: Overlay
    private var isInProximity = false
    private var isMouseDown = false
    private var penModeActive = false
    private var lastPressure: CGFloat = 0
    private var isMovingArea = false
    private var lastCentroid = CGPoint.zero
    private var contactFrames = 0           // consecutive 1-finger frames, for stroke-start debounce
    private var suppressDrawingUntilLift = false   // a multi-finger gesture happened; no drawing until all fingers off
    var onPenModeChange: ((Bool) -> Void)?  // notify UI (menu bar) on any toggle path

    private var center: CGPoint {
        CGPoint(x: drawRect.midX, y: drawRect.midY)
    }

    init(drawRect: CGRect, buttonRect: CGRect, screenSize: CGSize, overlay: Overlay) {
        self.drawRect = drawRect
        self.buttonRect = buttonRect
        self.screenSize = screenSize
        self.overlay = overlay
    }

    func togglePenMode() {
        setPenMode(!penModeActive)
    }

    func setPenMode(_ active: Bool) {
        guard active != penModeActive else {
            return
        }
        penModeActive = active
        penModeIsOn = active   // gate the mouse-blocking event tap
        if !penModeActive {
            endStroke()
        }
        overlay.setVisible(penModeActive)
        onPenModeChange?(penModeActive)
        let status = penModeActive ? "ON  — trackpad is now the pen tablet" : "OFF — trackpad is normal again"
        FileHandle.standardOutput.write(Data("\nPen mode \(status)\n".utf8))
    }

    func handle(sample: TouchSample) {
        // Pen mode off: leave the trackpad entirely alone so the normal cursor works.
        guard penModeActive else {
            return
        }

        // Three (or more) fingers down: drag the drawing area instead of drawing.
        if sample.touchingCount >= 3 {
            endStroke()
            suppressDrawingUntilLift = true
            moveDrawArea(centroid: sample.centroid)
            return
        }

        // Two fingers: ambiguous — almost always a 3-finger drag still landing or lifting. Drawing is a
        // strictly one-finger action, so latch the whole touch as a gesture and never draw until all
        // fingers leave. This catches a 0→1→2→3 start at the 2 stage, before the 3rd finger arrives.
        if sample.touchingCount == 2 {
            endStroke()
            suppressDrawingUntilLift = true
            return
        }

        // All fingers up: reset the per-touch latches.
        guard sample.hasContact else {
            contactFrames = 0
            isMovingArea = false
            suppressDrawingUntilLift = false
            endStroke()
            printHUD(point: center, pressure: 0, inProximity: false)
            return
        }

        // Exactly one finger, but this touch already went multi-finger — keep it suppressed.
        if suppressDrawingUntilLift {
            endStroke()
            return
        }

        let mappedPoint = mapToScreen(sample: sample)

        // Tapping anywhere in the pocket (when no stroke is in progress) toggles pen mode — never quits.
        // Checked BEFORE the stroke-start debounce so a quick tap registers instead of being swallowed.
        // Pocket is anchored at the draw area's top-left corner, sized 2w×1.5h to match makeHolePath.
        let pocketRect = CGRect(x: drawRect.minX, y: drawRect.minY, width: buttonRect.width * 2, height: buttonRect.height * 1.5)
        if !isInProximity, pocketRect.contains(mappedPoint) {
            togglePenMode()
            return
        }

        // ponytail: a 3-finger drag often starts with one finger landing first. Wait a few frames before
        // committing a stroke so that brief lone contact doesn't paint. Raise if drag-starts still leak a dot.
        let strokeStartDelayFrames = 3
        contactFrames += 1
        if contactFrames <= strokeStartDelayFrames {
            return
        }

        // ponytail: cap pressure rise rate so a hard/flat landing doesn't blob to max; falling stays instant.
        let maxRisePerFrame: CGFloat = 0.15
        let pressure = min(clamp(sample.pressure), lastPressure + maxRisePerFrame)
        lastPressure = pressure

        if !isInProximity {
            postTabletProximity(at: mappedPoint, entering: true)
            isInProximity = true
        }

        // Pressure and the button ride on the SAME tablet-subtype mouse event, so the app never sees a
        // button press without its pressure — that race was what stamped a max-pressure blob at the start.
        let type: CGEventType = isMouseDown ? .leftMouseDragged : .leftMouseDown
        postTabletMouse(type: type, at: mappedPoint, pressure: pressure)
        isMouseDown = true

        printHUD(point: mappedPoint, pressure: pressure, inProximity: true)
    }

    private func endStroke() {
        if isMouseDown {
            postTabletMouse(type: .leftMouseUp, at: center, pressure: 0)
            isMouseDown = false
        }
        if isInProximity {
            postTabletProximity(at: center, entering: false)
            isInProximity = false
        }
        lastPressure = 0
    }

    // Translate the drawing area by the three-finger centroid movement, clamped to the screen.
    private func moveDrawArea(centroid: CGPoint) {
        defer { lastCentroid = centroid }
        guard isMovingArea else {
            isMovingArea = true   // first frame just establishes the baseline
            return
        }

        // Trackpad y grows upward, screen top-left y grows downward — flip dy.
        let dx = (centroid.x - lastCentroid.x) * screenSize.width
        let dy = -(centroid.y - lastCentroid.y) * screenSize.height

        var moved = drawRect.offsetBy(dx: dx, dy: dy)
        moved.origin.x = min(max(moved.origin.x, 0), screenSize.width - moved.width)
        moved.origin.y = min(max(moved.origin.y, 0), screenSize.height - moved.height)
        drawRect = moved
        // Keep the button centered in the pocket (offsets w/2, h/4 for the 2w×1.5h pocket).
        buttonRect = CGRect(x: moved.minX + buttonRect.width * 0.5, y: moved.minY + buttonRect.height * 0.25, width: buttonRect.width, height: buttonRect.height)
        overlay.update(drawRectTopLeft: drawRect, buttonRectTopLeft: buttonRect)
    }

    private func mapToScreen(sample: TouchSample) -> CGPoint {
        let x = drawRect.minX + sample.x * drawRect.width
        let y = drawRect.minY + (1 - sample.y) * drawRect.height
        return CGPoint(x: x, y: y)
    }

    private func postTabletProximity(at point: CGPoint, entering: Bool) {
        guard let event = CGEvent(source: nil) else {
            return
        }

        event.type = .tabletProximity
        event.location = point
        event.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        event.setIntegerValueField(.tabletProximityEventPointerType, value: 1)
        event.setIntegerValueField(.tabletProximityEventDeviceID, value: 1)
        event.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 1)
        event.setIntegerValueField(.tabletProximityEventVendorID, value: 0)
        event.setIntegerValueField(.tabletProximityEventTabletID, value: 0)
        event.setIntegerValueField(.tabletProximityEventVendorPointerType, value: 0)
        event.setIntegerValueField(.tabletProximityEventVendorPointerSerialNumber, value: 0)
        event.setIntegerValueField(.tabletProximityEventVendorUniqueID, value: 1)
        event.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0)
        event.post(tap: .cghidEventTap)
    }

    // A tablet stroke on macOS is a left-mouse event carrying the tablet-point subtype + pressure.
    private func postTabletMouse(type: CGEventType, at point: CGPoint, pressure: CGFloat) {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else {
            return
        }

        let buttons: Int64 = type == .leftMouseUp ? 0 : 1
        event.setIntegerValueField(.mouseEventSubtype, value: tabletPointSubtype)
        event.setDoubleValueField(.mouseEventPressure, value: Double(pressure))
        event.setDoubleValueField(.tabletEventPointPressure, value: Double(pressure))
        event.setIntegerValueField(.tabletEventPointButtons, value: buttons)
        event.setDoubleValueField(.tabletEventTiltX, value: 0)
        event.setDoubleValueField(.tabletEventTiltY, value: 0)
        event.setIntegerValueField(.tabletEventDeviceID, value: 1)
        event.post(tap: .cghidEventTap)
    }

    private func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1)
    }

    private func printHUD(point: CGPoint, pressure: CGFloat, inProximity: Bool) {
        let line = String(
            format: "\rx=%7.1f y=%7.1f pressure=%0.3f inProximity=%@",
            point.x,
            point.y,
            pressure,
            inProximity ? "true" : "false"
        )
        FileHandle.standardOutput.write(Data(line.utf8))
    }
}

// Menu bar item: a Pen Mode toggle (checkmark tracks state from any toggle path) and Quit.
private final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let toggleItem = NSMenuItem(title: "Pen Mode", action: #selector(togglePen), keyEquivalent: "")
    private let bridge: TabletBridge

    init(bridge: TabletBridge) {
        self.bridge = bridge
        super.init()

        statusItem.button?.image = NSImage(systemSymbolName: "pencil.tip", accessibilityDescription: "Stylus")
        statusItem.button?.toolTip = "Stylus — trackpad pen tablet"

        let menu = NSMenu()
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu

        bridge.onPenModeChange = { [weak self] active in
            self?.toggleItem.state = active ? .on : .off
        }
    }

    @objc private func togglePen() { bridge.togglePenMode() }
    @objc private func quitApp() { NSApp.terminate(nil) }
}

private final class TrackpadTabletSpike {
    private let bridge: TabletBridge
    private let device: MTDeviceRef
    private var menuBar: MenuBarController?   // retained for the app's lifetime

    init?(screen: NSScreen) {
        guard let device = MTDeviceCreateDefault() else {
            fputs("Failed to create the default MultitouchSupport device.\n", stderr)
            return nil
        }

        // ponytail: assumes the main display at origin (0,0); multi-monitor mapping not handled.
        let drawRect = computeDrawRect(screenSize: screen.frame.size)
        // ponytail: fixed 16pt button, centered in the 2w×1.5h pocket (offsets w/2, h/4 track those factors in makeHolePath).
        let buttonSize: CGFloat = 16
        let buttonRect = CGRect(x: drawRect.minX + buttonSize * 0.5, y: drawRect.minY + buttonSize * 0.25, width: buttonSize, height: buttonSize)
        let overlay = Overlay(screenFrame: screen.frame, drawRectTopLeft: drawRect, buttonRectTopLeft: buttonRect)
        self.bridge = TabletBridge(drawRect: drawRect, buttonRect: buttonRect, screenSize: screen.frame.size, overlay: overlay)
        self.device = device
    }

    func run() {
        guard ensurePermissions() else {
            return
        }

        activeSpike = self
        MTRegisterContactFrameCallback(device, multitouchCallback)

        let startResult = MTDeviceStart(device, 0)
        guard startResult == 0 else {
            fputs("MTDeviceStart failed with code \(startResult). Check Input Monitoring permission.\n", stderr)
            return
        }

        installHotkeyMonitor()
        installMouseBlocker()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        menuBar = MenuBarController(bridge: bridge)
        print("Ready. Pen mode is OFF. Press Control+Option+Command+P to toggle pen mode, Control-C to quit.")
        app.run()
    }

    // Control+Option+Command+P toggles pen mode.
    // ponytail: hardcoded combo (keyCode 35 = 'P'); change keyCode/flags to rebind.
    private func installHotkeyMonitor() {
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let required: NSEvent.ModifierFlags = [.control, .option, .command]
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 35, mods == required {
                self?.bridge.togglePenMode()
            }
        }
    }

    func handleTouchFrame(sample: TouchSample) {
        bridge.handle(sample: sample)
    }

    private func ensurePermissions() -> Bool {
        var hasAllPermissions = true

        let axPromptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let axOptions = [axPromptKey: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(axOptions) {
            hasAllPermissions = false
            print("Accessibility permission is required to post CGEvents.")
            print("Open System Settings > Privacy & Security > Accessibility and allow the built binary.")
        }

        if !CGPreflightListenEventAccess() {
            hasAllPermissions = false
            _ = CGRequestListenEventAccess()
            print("Input Monitoring permission is required to read trackpad events reliably.")
            print("Open System Settings > Privacy & Security > Input Monitoring and allow the built binary or Terminal.")
        }

        if !CGPreflightPostEventAccess() {
            hasAllPermissions = false
            _ = CGRequestPostEventAccess()
            print("macOS denied event posting. Re-enable Accessibility for the binary, then re-run it.")
        }

        if !hasAllPermissions {
            print("After granting permissions, quit and launch the tool again.")
        }

        return hasAllPermissions
    }
}

guard let mainScreen = NSScreen.main else {
    fputs("No main screen detected.\n", stderr)
    exit(1)
}

guard let spike = TrackpadTabletSpike(screen: mainScreen) else {
    exit(1)
}

spike.run()
