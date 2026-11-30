import AppKit
import ApplicationServices
import CoreGraphics
import CoreMediaIO
import Darwin
import Foundation
import QuartzCore

private let protocolVersion = 13
// Pre-break warning: a pulsing glow, in the break type's warning colour, around every display's edges plus a
// large countdown card in the center of each display. It replaces the native
// notification, which macOS mutes during calls. RustEyes re-sends
// `showPreBreakWarning` at its final 5-second notice, which switches the glow to
// the fast pulse.
private let preBreakWarningFastPulseLeadMs: UInt64 = 5_000
private let preBreakWarningSlowPulseSeconds: CFTimeInterval = 1.6
private let preBreakWarningFastPulseSeconds: CFTimeInterval = 0.5
private let preBreakWarningGraceMs: UInt64 = 5_000
private let preBreakWarningBorderWidth: CGFloat = 10
private let preBreakWarningGlowRadius: CGFloat = 24
private let preBreakWarningPulseAnimationKey = "preBreakWarningPulse"
private let preBreakCardSize = NSSize(width: 520, height: 220)
private let preBreakCardCornerRadius: CGFloat = 28
private let preBreakCardTickSeconds: TimeInterval = 0.25
// Played once when the warning first appears; a system sound from
// /System/Library/Sounds.
private let preBreakWarningSoundName = "Glass"
private let directInvocationExitCode: Int32 = 2
private let directInvocationMessage =
    "rusteyes-macos-helper is an internal RustEyes helper. Start RustEyes with the main rusteyes binary; do not run this helper directly."
private let anyInputEventType = CGEventType(rawValue: UInt32.max)!
private let defaultBreakMessage = "Take a break"
private let lockControlLabel = "Lock after break"
private let lockControlRequestedLabel = "Locking after break"
private let sessionScreenIsLockedKey = "CGSSessionScreenIsLocked"
private let loginFrameworkPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
private let lockScreenSymbolName = "SACLockScreenImmediate"
private typealias LockScreenImmediate = @convention(c) () -> Void

private enum ProtocolError: Error, CustomStringConvertible {
    case invalidJSON
    case invalidMessage
    case incompatibleVersion(Int)
    case invalidActivitySample
    case inputBlockingUnavailable
    case lockScreenUnavailable(String)

    var description: String {
        switch self {
        case .invalidJSON:
            return "invalid JSON message"
        case .invalidMessage:
            return "invalid protocol message"
        case .incompatibleVersion(let version):
            return "incompatible protocol version \(version)"
        case .invalidActivitySample:
            return "invalid activity sample"
        case .inputBlockingUnavailable:
            return "failed to create macOS input event tap; grant Accessibility and Input Monitoring permissions to RustEyes"
        case .lockScreenUnavailable(let reason):
            return "failed to lock macOS session: \(reason)"
        }
    }
}

private struct BreakOverlayState {
    var message: String
    var remainingMs: UInt64
    var lockAfterBreak: Bool
}

private final class InputBlocker {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    var mouseDownHandler: ((CGPoint) -> Void)?

    func enable() throws {
        guard eventTap == nil else {
            return
        }

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: inputBlockingEventMask(),
            callback: inputBlockingEventCallback,
            userInfo: userInfo
        ) else {
            throw ProtocolError.inputBlockingUnavailable
        }

        guard let runLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            eventTap,
            0
        ) else {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            throw ProtocolError.inputBlockingUnavailable
        }

        self.eventTap = eventTap
        self.runLoopSource = runLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    func disable() {
        guard let eventTap else {
            return
        }

        CGEvent.tapEnable(tap: eventTap, enable: false)
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        self.eventTap = nil
        self.runLoopSource = nil
    }

    func reenableIfActive() {
        guard let eventTap else {
            return
        }

        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reenableIfActive()
            return Unmanaged.passUnretained(event)
        }

        if isMouseDownEvent(type) {
            let location = event.location
            if Thread.isMainThread {
                mouseDownHandler?(location)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.mouseDownHandler?(location)
                }
            }
        }

        return nil
    }
}

private final class BreakOverlayController {
    private var windows: [NSWindow] = []
    private let preBreakWarning = PreBreakWarningController()
    private let inputBlocker = InputBlocker()
    private var applicationPrepared = false
    private var state: BreakOverlayState?
    private var lockAfterBreakRequested = false
    // Watchdog A: fires if the countdown reaches 0:00 but no finish/clear arrives.
    // Watchdog B: fires if RustEyes stops talking to the helper entirely while an
    // overlay is up. Both live on the main queue so they fire even when the
    // protocol thread is blocked on a read, and their handlers run on the main
    // thread so they can call `clear()` directly. See main.swift watchdog notes.
    private let zeroWatchdogTimeout = watchdogTimeout(defaultSeconds: 1)
    private let heartbeatWatchdogTimeout = watchdogTimeout(defaultSeconds: 10)
    // Watchdog C: a wall-clock deadline at the break's expected end plus a
    // grace period. Unlike A and B it does not depend on RustEyes behaving: a
    // healthy RustEyes that keeps polling but never finishes (for example while
    // it waits for a locked session to unlock) cannot hold input past it. Wall
    // time keeps counting through system sleep.
    private let breakDeadlineGrace = watchdogTimeout(defaultSeconds: 15)
    private var zeroWatchdog: DispatchSourceTimer?
    private var heartbeatWatchdog: DispatchSourceTimer?
    private var breakDeadlineWatchdog: DispatchSourceTimer?

    func show(state: BreakOverlayState) throws {
        prepareApplication()
        clear()
        self.state = state
        lockAfterBreakRequested = false
        inputBlocker.mouseDownHandler = { [weak self] location in
            self?.handleMouseDown(at: location)
        }
        try inputBlocker.enable()

        for screen in NSScreen.screens {
            let window = overlayWindow(for: screen, state: state)
            windows.append(window)
            window.orderFrontRegardless()
        }
        NSCursor.arrow.set()
        // The overlay is now blocking input; start the liveness and deadline
        // watchdogs so the tap is released even if RustEyes never clears it.
        resetHeartbeatWatchdog()
        resetBreakDeadlineWatchdog(remainingMs: state.remainingMs)
    }

    func update(remainingMs: UInt64, lockAfterBreak: Bool, message: String?) {
        guard var state else {
            return
        }

        if let message {
            state.message = message
        }
        state.remainingMs = remainingMs
        state.lockAfterBreak = lockAfterBreak
        self.state = state
        updateWindows(with: state)

        // An update is a sign of life from RustEyes and carries the current
        // remaining time, which moves the hard deadline.
        resetHeartbeatWatchdog()
        resetBreakDeadlineWatchdog(remainingMs: remainingMs)
        if remainingMs == 0 {
            armZeroWatchdog()
        } else {
            disarmZeroWatchdog()
        }
    }

    /// Records that a message was received from RustEyes while an overlay is up,
    /// keeping the heartbeat watchdog from firing. Called from the activity poll
    /// path, which otherwise sends no `update`.
    func noteHeartbeat() {
        resetHeartbeatWatchdog()
    }

    func showPreBreakWarning(breakName: String, startsAfterMs: UInt64, color: NSColor) {
        // The warning only leads up to a break; never draw it over one.
        guard state == nil else {
            return
        }
        prepareApplication()
        preBreakWarning.show(breakName: breakName, startsAfterMs: startsAfterMs, color: color)
    }

    func clearPreBreakWarning() {
        preBreakWarning.clear()
    }

    func takeLockAfterBreakRequest() -> Bool {
        let requested = lockAfterBreakRequested
        lockAfterBreakRequested = false
        return requested
    }

    func clear() {
        preBreakWarning.clear()
        disarmZeroWatchdog()
        disarmHeartbeatWatchdog()
        disarmBreakDeadlineWatchdog()
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        inputBlocker.disable()
        inputBlocker.mouseDownHandler = nil
        state = nil
        lockAfterBreakRequested = false
    }

    private func armZeroWatchdog() {
        // Arm once on the first 0:00 update. The stuck state streams
        // `updateBreak {0}` every ~500ms, so re-arming would prevent it ever
        // firing; let the original deadline stand.
        guard zeroWatchdog == nil else {
            return
        }
        zeroWatchdog = scheduleWatchdog(
            after: zeroWatchdogTimeout,
            reason: "countdown reached 0:00 but no finish arrived"
        )
    }

    private func disarmZeroWatchdog() {
        zeroWatchdog?.cancel()
        zeroWatchdog = nil
    }

    private func resetHeartbeatWatchdog() {
        guard state != nil else {
            return
        }
        disarmHeartbeatWatchdog()
        heartbeatWatchdog = scheduleWatchdog(
            after: heartbeatWatchdogTimeout,
            reason: "no messages from RustEyes while a break overlay was active"
        )
    }

    private func disarmHeartbeatWatchdog() {
        heartbeatWatchdog?.cancel()
        heartbeatWatchdog = nil
    }

    private func resetBreakDeadlineWatchdog(remainingMs: UInt64) {
        guard state != nil else {
            return
        }
        disarmBreakDeadlineWatchdog()
        let remaining = DispatchTimeInterval.milliseconds(Int(min(remainingMs, UInt64(Int32.max))))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + remaining + breakDeadlineGrace)
        installWatchdogHandler(
            on: timer,
            reason: "break overlay outlived its deadline"
        )
        timer.resume()
        breakDeadlineWatchdog = timer
    }

    private func disarmBreakDeadlineWatchdog() {
        breakDeadlineWatchdog?.cancel()
        breakDeadlineWatchdog = nil
    }

    private func scheduleWatchdog(
        after timeout: DispatchTimeInterval,
        reason: String
    ) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + timeout)
        installWatchdogHandler(on: timer, reason: reason)
        timer.resume()
        return timer
    }

    private func installWatchdogHandler(on timer: DispatchSourceTimer, reason: String) {
        timer.setEventHandler { [weak self] in
            writeStandardErrorLine(
                "watchdog fired (\(reason)); force-clearing break overlay to release input"
            )
            self?.clear()
        }
    }

    private func overlayWindow(for screen: NSScreen, state: BreakOverlayState) -> NSWindow {
        let frame = screen.frame
        // With a `screen:` argument, AppKit treats `contentRect` as relative to
        // that screen's origin, so passing the global `screen.frame` pushed every
        // non-primary overlay off its display. Create at the screen's local
        // origin, then pin the window to the global frame explicitly.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: frame.size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(frame, display: false)
        window.backgroundColor = .black
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]
        window.contentView = BreakOverlayView(
            frame: NSRect(origin: .zero, size: frame.size),
            state: state
        )
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.isOpaque = true
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        return window
    }

    private func handleMouseDown(at location: CGPoint) {
        guard let state, !state.lockAfterBreak else {
            return
        }

        for point in screenPointCandidates(fromQuartzEventLocation: location) {
            if requestLockAfterBreak(atScreenPoint: point) {
                return
            }
        }
    }

    private func screenPointCandidates(fromQuartzEventLocation point: CGPoint) -> [CGPoint] {
        let flippedPoint = flippedScreenPoint(point)
        if abs(flippedPoint.x - point.x) < 0.5 && abs(flippedPoint.y - point.y) < 0.5 {
            return [point]
        }

        return [point, flippedPoint]
    }

    private func flippedScreenPoint(_ point: CGPoint) -> CGPoint {
        // Quartz global coordinates put the origin at the top-left of the
        // primary display with y growing down; AppKit puts it at the
        // bottom-left of the primary display with y growing up. The flip is
        // always about the primary display's height, not the union of all
        // displays, or clicks on screens of different heights miss.
        guard let primaryFrame = NSScreen.screens.first?.frame else {
            return point
        }
        return CGPoint(x: point.x, y: primaryFrame.maxY - point.y)
    }

    private func requestLockAfterBreak(atScreenPoint point: CGPoint) -> Bool {
        for window in windows {
            guard let view = window.contentView as? BreakOverlayView else {
                continue
            }

            let localPoint = CGPoint(
                x: point.x - window.frame.minX,
                y: point.y - window.frame.minY
            )
            if view.bounds.contains(localPoint), view.lockControlContains(localPoint) {
                markLockAfterBreakRequested()
                return true
            }
        }

        return false
    }

    private func markLockAfterBreakRequested() {
        guard var state, !state.lockAfterBreak else {
            return
        }

        state.lockAfterBreak = true
        self.state = state
        lockAfterBreakRequested = true
        updateWindows(with: state)
    }

    private func updateWindows(with state: BreakOverlayState) {
        for window in windows {
            if let view = window.contentView as? BreakOverlayView {
                view.update(state: state)
            }
        }
    }

    private func prepareApplication() {
        guard !applicationPrepared else {
            return
        }

        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        applicationPrepared = true
    }
}

/// Click-through, non-activating glow around every display plus a countdown
/// card in its center, shown shortly before a break. Both are excluded from
/// screen capture so call participants do not see them while the screen is
/// shared.
private final class PreBreakWarningController {
    private var windows: [NSWindow] = []
    private var cards: [PreBreakCardView] = []
    private var pulseSeconds: CFTimeInterval?
    private var expiryTimer: DispatchSourceTimer?
    private var countdownTimer: Timer?
    private var deadline = Date()
    private var color: NSColor?

    func show(breakName: String, startsAfterMs: UInt64, color: NSColor) {
        if self.color != color {
            self.color = color
            for window in windows {
                (window.contentView as? PreBreakWarningView)?.setColor(color)
            }
            for card in cards {
                card.setColor(color)
            }
        }

        let period = startsAfterMs > preBreakWarningFastPulseLeadMs
            ? preBreakWarningSlowPulseSeconds
            : preBreakWarningFastPulseSeconds
        deadline = Date().addingTimeInterval(TimeInterval(startsAfterMs) / 1_000)

        if windows.isEmpty {
            for screen in NSScreen.screens {
                let window = warningWindow(for: screen, color: color)
                windows.append(window)
                window.orderFrontRegardless()

                let card = PreBreakCardView(frame: NSRect(origin: .zero, size: preBreakCardSize))
                card.setColor(color)
                let cardWindow = cardWindow(for: screen, card: card)
                cards.append(card)
                windows.append(cardWindow)
                cardWindow.orderFrontRegardless()
            }
            NSSound(named: NSSound.Name(preBreakWarningSoundName))?.play()
            startCountdown()
        }

        for card in cards {
            card.update(breakName: breakName, remainingMs: remainingMs())
        }

        if pulseSeconds != period {
            pulseSeconds = period
            for window in windows {
                (window.contentView as? PreBreakWarningView)?.pulse(periodSeconds: period)
            }
        }

        scheduleExpiry(afterMs: min(startsAfterMs, UInt64(UInt32.max)) + preBreakWarningGraceMs)
    }

    func clear() {
        expiryTimer?.cancel()
        expiryTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        cards.removeAll()
        pulseSeconds = nil
        color = nil
    }

    private func remainingMs() -> UInt64 {
        let remaining = deadline.timeIntervalSinceNow
        return remaining > 0 ? UInt64((remaining * 1_000).rounded(.up)) : 0
    }

    /// Counts the card down locally so it needs no ticks from RustEyes; each
    /// `show` re-anchors the deadline.
    private func startCountdown() {
        let timer = Timer(timeInterval: preBreakCardTickSeconds, repeats: true) { [weak self] _ in
            guard let self else {
                return
            }
            let remaining = self.remainingMs()
            for card in self.cards {
                card.update(remainingMs: remaining)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    private func cardWindow(for screen: NSScreen, card: PreBreakCardView) -> NSWindow {
        let frame = screen.frame
        let cardFrame = NSRect(
            x: frame.midX - preBreakCardSize.width / 2,
            y: frame.midY - preBreakCardSize.height / 2,
            width: preBreakCardSize.width,
            height: preBreakCardSize.height
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: preBreakCardSize),
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(cardFrame, display: false)
        window.backgroundColor = .clear
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]
        window.contentView = card
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.sharingType = .none
        return window
    }

    private func scheduleExpiry(afterMs milliseconds: UInt64) {
        expiryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(Int(milliseconds)))
        timer.setEventHandler { [weak self] in
            self?.clear()
        }
        timer.resume()
        expiryTimer = timer
    }

    private func warningWindow(for screen: NSScreen, color: NSColor) -> NSWindow {
        let frame = screen.frame
        // Same zero-origin + setFrame dance as the break overlay; see
        // `BreakOverlayController.overlayWindow(for:state:)`.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: frame.size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false,
            screen: screen
        )
        window.setFrame(frame, display: false)
        window.backgroundColor = .clear
        window.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary,
        ]
        let view = PreBreakWarningView(frame: NSRect(origin: .zero, size: frame.size))
        view.setColor(color)
        window.contentView = view
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.sharingType = .none
        return window
    }
}

private final class PreBreakWarningView: NSView {
    private let glowLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        glowLayer.frame = bounds
        glowLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        glowLayer.borderWidth = preBreakWarningBorderWidth
        // The shadow follows the border's alpha, so it spreads a soft glow
        // inward from the screen edge.
        glowLayer.shadowOffset = .zero
        glowLayer.shadowOpacity = 1
        glowLayer.shadowRadius = preBreakWarningGlowRadius
        glowLayer.opacity = 1
        layer?.addSublayer(glowLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PreBreakWarningView does not support coder initialization")
    }

    override var isOpaque: Bool {
        false
    }

    func setColor(_ color: NSColor) {
        glowLayer.borderColor = color.cgColor
        glowLayer.shadowColor = color.cgColor
    }

    func pulse(periodSeconds: CFTimeInterval) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0.2
        animation.toValue = 1.0
        animation.duration = periodSeconds / 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        glowLayer.removeAnimation(forKey: preBreakWarningPulseAnimationKey)
        glowLayer.add(animation, forKey: preBreakWarningPulseAnimationKey)
    }
}

/// The center-of-screen pre-break countdown: "<name> break in" over a large
/// m:ss countdown.
private final class PreBreakCardView: NSView {
    private let titleLabel = NSTextField(labelWithString: "")
    private let countdownLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "Wrap up what you are doing")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        layer?.cornerRadius = preBreakCardCornerRadius
        layer?.borderWidth = 3

        titleLabel.font = NSFont.systemFont(ofSize: 30, weight: .semibold)
        titleLabel.textColor = .white
        countdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 92, weight: .bold)
        hintLabel.font = NSFont.systemFont(ofSize: 18, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.7)

        let stack = NSStackView(views: [titleLabel, countdownLabel, hintLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        for label in [titleLabel, countdownLabel, hintLabel] {
            label.alignment = .center
            label.lineBreakMode = .byTruncatingTail
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -40),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("PreBreakCardView does not support coder initialization")
    }

    func setColor(_ color: NSColor) {
        layer?.borderColor = color.cgColor
        countdownLabel.textColor = color
    }

    func update(breakName: String, remainingMs: UInt64) {
        titleLabel.stringValue = "\(breakName.prefix(1).uppercased())\(breakName.dropFirst()) break in"
        update(remainingMs: remainingMs)
    }

    func update(remainingMs: UInt64) {
        let text = remainingTimeText(remainingMs)
        if countdownLabel.stringValue != text {
            countdownLabel.stringValue = text
        }
    }
}

private final class BreakOverlayView: NSView {
    private var state: BreakOverlayState

    init(frame frameRect: NSRect, state: BreakOverlayState) {
        self.state = state
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BreakOverlayView does not support coder initialization")
    }

    override var isOpaque: Bool {
        true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    func update(state: BreakOverlayState) {
        self.state = state
        needsDisplay = true
    }

    func lockControlContains(_ point: CGPoint) -> Bool {
        overlayLayout().lockControlRect.contains(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()
        let layout = overlayLayout()

        drawMessage(in: layout.messageRect, fontSize: layout.messageFontSize)
        drawRemainingTime(in: layout.remainingRect)
        drawLockControl(layout)
    }

    private func drawMessage(in rect: NSRect, fontSize: CGFloat) {
        attributedMessage(fontSize: fontSize).draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }

    private func drawRemainingTime(in rect: NSRect) {
        attributedCenteredText(
            remainingTimeText(state.remainingMs),
            font: NSFont.monospacedDigitSystemFont(ofSize: 36, weight: .regular),
            color: .white
        )
        .draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    private func drawLockControl(_ layout: OverlayLayout) {
        let path = NSBezierPath(
            roundedRect: layout.lockControlRect,
            xRadius: 4,
            yRadius: 4
        )
        let textColor: NSColor

        if state.lockAfterBreak {
            NSColor.white.setFill()
            path.fill()
            textColor = .black
        } else {
            NSColor.white.setStroke()
            path.lineWidth = 1
            path.stroke()
            textColor = .white
        }

        attributedCenteredText(
            lockControlText(),
            font: NSFont.systemFont(ofSize: layout.lockControlFontSize, weight: .medium),
            color: textColor
        )
        .draw(
            with: layout.lockControlTextRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }

    private func overlayLayout() -> OverlayLayout {
        let availableWidth = max(bounds.width * 0.8, 1)
        let availableHeight = max(bounds.height * 0.8, 1)
        let verticalGap: CGFloat = 18
        let remainingHeight: CGFloat = 42
        let controlHeight: CGFloat = 40
        let maxMessageHeight = max(
            availableHeight - remainingHeight - controlHeight - verticalGap * 2,
            20
        )

        var fontSize = min(max(min(bounds.width, bounds.height) / 12, 24), 72)
        var renderedMessage = attributedMessage(fontSize: fontSize)
        var textBounds = measuredBounds(for: renderedMessage, width: availableWidth)

        while textBounds.height > maxMessageHeight && fontSize > 18 {
            fontSize -= 2
            renderedMessage = attributedMessage(fontSize: fontSize)
            textBounds = measuredBounds(for: renderedMessage, width: availableWidth)
        }

        let messageHeight = min(max(textBounds.height.rounded(.up), 20), maxMessageHeight)
        let totalHeight = messageHeight + remainingHeight + controlHeight + verticalGap * 2
        let top = bounds.midY + totalHeight / 2
        let messageRect = NSRect(
            x: bounds.midX - availableWidth / 2,
            y: top - messageHeight,
            width: availableWidth,
            height: messageHeight
        )
        let remainingRect = NSRect(
            x: bounds.midX - availableWidth / 2,
            y: messageRect.minY - verticalGap - remainingHeight,
            width: availableWidth,
            height: remainingHeight
        )
        let controlFontSize = lockControlFontSize(maxWidth: availableWidth)
        let controlWidth = lockControlWidth(maxWidth: availableWidth, fontSize: controlFontSize)
        let controlRect = NSRect(
            x: bounds.midX - controlWidth / 2,
            y: remainingRect.minY - verticalGap - controlHeight,
            width: controlWidth,
            height: controlHeight
        )
        let textRect = controlRect.insetBy(dx: 16, dy: 9)

        return OverlayLayout(
            messageRect: messageRect,
            messageFontSize: fontSize,
            remainingRect: remainingRect,
            lockControlRect: controlRect,
            lockControlTextRect: textRect,
            lockControlFontSize: controlFontSize
        )
    }

    private func lockControlWidth(maxWidth: CGFloat, fontSize: CGFloat) -> CGFloat {
        let text = attributedCenteredText(
            lockControlText(),
            font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            color: .white
        )
        let textWidth = measuredBounds(for: text, width: .greatestFiniteMagnitude).width
        return min(max(textWidth + 32, 160), maxWidth)
    }

    private func lockControlFontSize(maxWidth: CGFloat) -> CGFloat {
        var fontSize: CGFloat = 18
        while fontSize > 12 {
            let font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
            let text = attributedCenteredText(lockControlText(), font: font, color: .white)
            let textWidth = measuredBounds(for: text, width: .greatestFiniteMagnitude).width
            if textWidth + 32 <= maxWidth {
                return fontSize
            }
            fontSize -= 1
        }

        return fontSize
    }

    private func attributedMessage(fontSize: CGFloat) -> NSAttributedString {
        attributedCenteredText(
            state.message,
            font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            color: .white
        )
    }

    private func attributedCenteredText(
        _ text: String,
        font: NSFont,
        color: NSColor
    ) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraphStyle,
            ]
        )
    }

    private func measuredBounds(for message: NSAttributedString, width: CGFloat) -> NSRect {
        message.boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
    }

    private func lockControlText() -> String {
        state.lockAfterBreak ? lockControlRequestedLabel : lockControlLabel
    }
}

private struct OverlayLayout {
    let messageRect: NSRect
    let messageFontSize: CGFloat
    let remainingRect: NSRect
    let lockControlRect: NSRect
    let lockControlTextRect: NSRect
    let lockControlFontSize: CGFloat
}

private func remainingTimeText(_ remainingMs: UInt64) -> String {
    let seconds = remainingMs / 1_000 + (remainingMs % 1_000 == 0 ? 0 : 1)
    let hours = seconds / 3_600
    let minutes = (seconds % 3_600) / 60
    let remainingSeconds = seconds % 60

    if hours > 0 {
        return "\(hours):\(paddedTimeComponent(minutes)):\(paddedTimeComponent(remainingSeconds))"
    }

    return "\(minutes):\(paddedTimeComponent(remainingSeconds))"
}

private func paddedTimeComponent(_ value: UInt64) -> String {
    value < 10 ? "0\(value)" : "\(value)"
}

private func inputBlockingEventMask() -> CGEventMask {
    inputBlockingEventTypes().reduce(CGEventMask(0)) { eventMask, eventType in
        eventMask | (CGEventMask(1) << eventType.rawValue)
    }
}

private func inputBlockingEventTypes() -> [CGEventType] {
    [
        .leftMouseDown,
        .leftMouseUp,
        .rightMouseDown,
        .rightMouseUp,
        .mouseMoved,
        .leftMouseDragged,
        .rightMouseDragged,
        .keyDown,
        .keyUp,
        .flagsChanged,
        .scrollWheel,
        .tabletPointer,
        .tabletProximity,
        .otherMouseDown,
        .otherMouseUp,
        .otherMouseDragged,
    ]
}

private func inputBlockingEventCallback(
    _: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return nil
    }

    let inputBlocker = Unmanaged<InputBlocker>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    return inputBlocker.handle(type: type, event: event)
}

private func isMouseDownEvent(_ type: CGEventType) -> Bool {
    type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
}

private let messageDecoder = JSONDecoder()
private let messageEncoder = JSONEncoder()

private enum DaemonMessage {
    case hello(HelloCommand)
    case preflightPermissions
    case startBreak(StartBreakCommand)
    case updateBreak(UpdateBreakCommand)
    case finishBreak(FinishBreakCommand)
    case clearBreak
    case showPreBreakWarning(ShowPreBreakWarningCommand)
    case clearPreBreakWarning
    case pollActivity
    case shutdown
}

private enum HelperCommand: String, Encodable {
    case startBreak
    case updateBreak
    case finishBreak
    case clearBreak
    case showPreBreakWarning
    case clearPreBreakWarning
}

private struct MessageEnvelope: Decodable {
    let type: String
}

private struct HelloCommand: Decodable {
    let version: Int
}

private struct StartBreakCommand: Decodable {
    let breakInfo: BreakInfo

    private enum CodingKeys: String, CodingKey {
        case breakInfo = "break"
    }
}

private struct BreakInfo: Decodable {
    let durationMs: UInt64
    let message: String
    let autolock: Bool

    private enum CodingKeys: String, CodingKey {
        case durationMs
        case message
        case autolock
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        durationMs = try container.decode(UInt64.self, forKey: .durationMs)
        message = (try? container.decode(String.self, forKey: .message)) ?? ""
        autolock = try container.decode(Bool.self, forKey: .autolock)
    }
}

private struct UpdateBreakCommand: Decodable {
    let remainingMs: UInt64
    let lockAfter: Bool
    let message: String?
}

private struct FinishBreakCommand: Decodable {
    let lockAfter: Bool
}

private struct ShowPreBreakWarningCommand: Decodable {
    let breakName: String
    let startsAfterMs: UInt64
    /// The break type's warning colour as 0xRRGGBB.
    let colorRgb: UInt32

    var color: NSColor {
        NSColor(
            srgbRed: CGFloat((colorRgb >> 16) & 0xFF) / 255,
            green: CGFloat((colorRgb >> 8) & 0xFF) / 255,
            blue: CGFloat(colorRgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

private struct ReadyMessage: Encodable {
    let type = "ready"
    let version: Int
}

private struct PreflightResultMessage: Encodable {
    let type = "preflightResult"
    let accessibilityTrusted: Bool
    let inputMonitoringTrusted: Bool
}

private struct ActivitySampleMessage: Encodable {
    let type = "activitySample"
    let idleMs: UInt64
    let sessionLocked: Bool
    let lockAfterBreakRequested: Bool
    let cameraInUse: Bool
}

private struct CommandCompleteMessage: Encodable {
    let type = "commandComplete"
    let command: HelperCommand
}

private struct ShutdownCompleteMessage: Encodable {
    let type = "shutdownComplete"
}

private struct ErrorMessage: Encodable {
    let type = "error"
    let message: String
}

private func parseMessage(_ line: String) throws -> DaemonMessage {
    guard let data = line.data(using: .utf8) else {
        throw ProtocolError.invalidJSON
    }

    let envelope: MessageEnvelope
    do {
        envelope = try messageDecoder.decode(MessageEnvelope.self, from: data)
    } catch {
        throw ProtocolError.invalidJSON
    }

    switch envelope.type {
    case "hello":
        return .hello(try decodeMessage(HelloCommand.self, from: data))
    case "preflightPermissions":
        return .preflightPermissions
    case "startBreak":
        return .startBreak(try decodeMessage(StartBreakCommand.self, from: data))
    case "updateBreak":
        return .updateBreak(try decodeMessage(UpdateBreakCommand.self, from: data))
    case "finishBreak":
        return .finishBreak(try decodeMessage(FinishBreakCommand.self, from: data))
    case "clearBreak":
        return .clearBreak
    case "showPreBreakWarning":
        return .showPreBreakWarning(try decodeMessage(ShowPreBreakWarningCommand.self, from: data))
    case "clearPreBreakWarning":
        return .clearPreBreakWarning
    case "pollActivity":
        return .pollActivity
    case "shutdown":
        return .shutdown
    default:
        throw ProtocolError.invalidMessage
    }
}

private func decodeMessage<T: Decodable>(_ messageType: T.Type, from data: Data) throws -> T {
    do {
        return try messageDecoder.decode(messageType, from: data)
    } catch {
        throw ProtocolError.invalidMessage
    }
}

private func writeMessage<T: Encodable>(_ message: T) throws {
    let data = try messageEncoder.encode(message)
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

private func writeError(_ error: Error) {
    try? writeMessage(ErrorMessage(message: String(describing: error)))
}

private func writeCommandComplete(_ command: HelperCommand) throws {
    try writeMessage(CommandCompleteMessage(command: command))
}

private func writeStandardErrorLine(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}

/// Resolves a watchdog timeout, allowing `RUSTEYES_HELPER_WATCHDOG_MS` to shorten
/// both watchdogs for manual testing.
private func watchdogTimeout(defaultSeconds: Double) -> DispatchTimeInterval {
    if let raw = ProcessInfo.processInfo.environment["RUSTEYES_HELPER_WATCHDOG_MS"],
        let milliseconds = Int(raw), milliseconds > 0
    {
        return .milliseconds(milliseconds)
    }

    return .milliseconds(Int(defaultSeconds * 1000))
}

private func exitAfterDirectInvocationMessage() -> Never {
    writeStandardErrorLine(directInvocationMessage)
    exit(directInvocationExitCode)
}

private func handleHello(_ message: HelloCommand) throws {
    let version = message.version
    guard version == protocolVersion else {
        throw ProtocolError.incompatibleVersion(version)
    }

    try writeMessage(ReadyMessage(version: protocolVersion))
}

private func handlePreflightPermissions() throws {
    let accessibilityTrusted = requestAccessibilityTrust()
    let inputMonitoringTrusted = CGPreflightListenEventAccess()

    try writeMessage(PreflightResultMessage(
        accessibilityTrusted: accessibilityTrusted,
        inputMonitoringTrusted: inputMonitoringTrusted
    ))
}

private func requestAccessibilityTrust() -> Bool {
    let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let options = [promptKey: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(options)
}

private func handleStartBreak(_ command: StartBreakCommand, overlay: BreakOverlayController) throws {
    let state = breakOverlayState(from: command)
    try runThrowingOnMain {
        try overlay.show(state: state)
    }
}

private func handleUpdateBreak(_ command: UpdateBreakCommand, overlay: BreakOverlayController) {
    runOnMain {
        overlay.update(
            remainingMs: command.remainingMs,
            lockAfterBreak: command.lockAfter,
            message: command.message
        )
    }
}

private func handleFinishBreak(_ command: FinishBreakCommand, overlay: BreakOverlayController) throws {
    clearBreakOverlay(overlay)
    runOnMain {
        NSSound.beep()
    }

    if command.lockAfter {
        try lockScreenImmediately()
    }
}

private func handlePollActivity(overlay: BreakOverlayController) throws {
    let idleSeconds = CGEventSource.secondsSinceLastEventType(
        .combinedSessionState,
        eventType: anyInputEventType
    )
    guard idleSeconds.isFinite, idleSeconds >= 0 else {
        throw ProtocolError.invalidActivitySample
    }

    let idleMilliseconds = min(idleSeconds * 1000, Double(UInt64.max))
    let sessionLocked = isSessionLocked()
    let lockAfterBreakRequested = runReturningOnMain { () -> Bool in
        overlay.noteHeartbeat()
        return overlay.takeLockAfterBreakRequest()
    }
    try writeMessage(ActivitySampleMessage(
        idleMs: UInt64(idleMilliseconds),
        sessionLocked: sessionLocked,
        lockAfterBreakRequested: lockAfterBreakRequested,
        cameraInUse: isAnyCameraInUse()
    ))
}

/// Reports whether any camera is streaming to any process, which RustEyes
/// treats as being in a call. `DeviceIsRunningSomewhere` is a CoreMediaIO
/// hardware property, so reading it needs no camera (TCC) permission.
private func isAnyCameraInUse() -> Bool {
    let systemObject = CMIOObjectID(kCMIOObjectSystemObject)
    var devicesAddress = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
    )
    var dataSize: UInt32 = 0
    guard CMIOObjectGetPropertyDataSize(
        systemObject, &devicesAddress, 0, nil, &dataSize
    ) == kCMIOHardwareNoError else {
        return false
    }

    let deviceCount = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
    guard deviceCount > 0 else {
        return false
    }
    var devices = [CMIOObjectID](repeating: 0, count: deviceCount)
    var dataUsed: UInt32 = 0
    guard CMIOObjectGetPropertyData(
        systemObject, &devicesAddress, 0, nil, dataSize, &dataUsed, &devices
    ) == kCMIOHardwareNoError else {
        return false
    }

    var runningAddress = CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard)
    )
    for device in devices {
        var isRunning: UInt32 = 0
        var runningUsed: UInt32 = 0
        let status = CMIOObjectGetPropertyData(
            device,
            &runningAddress,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &runningUsed,
            &isRunning
        )
        if status == kCMIOHardwareNoError && isRunning != 0 {
            return true
        }
    }
    return false
}

private func isSessionLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
        return false
    }

    if let locked = session[sessionScreenIsLockedKey] as? Bool {
        return locked
    }
    if let locked = session[sessionScreenIsLockedKey] as? NSNumber {
        return locked.boolValue
    }

    return false
}

private func breakOverlayState(from command: StartBreakCommand) -> BreakOverlayState {
    let trimmed = command.breakInfo.message.trimmingCharacters(in: .whitespacesAndNewlines)
    let message = trimmed.isEmpty ? defaultBreakMessage : command.breakInfo.message

    return BreakOverlayState(
        message: message,
        remainingMs: command.breakInfo.durationMs,
        lockAfterBreak: command.breakInfo.autolock
    )
}

private func lockScreenImmediately() throws {
    clearDynamicLoaderError()
    guard let handle = dlopen(loginFrameworkPath, RTLD_LAZY) else {
        throw ProtocolError.lockScreenUnavailable(
            "could not open \(loginFrameworkPath): \(dynamicLoaderError())"
        )
    }
    defer {
        _ = dlclose(handle)
    }

    clearDynamicLoaderError()
    guard let symbol = dlsym(handle, lockScreenSymbolName) else {
        throw ProtocolError.lockScreenUnavailable(
            "could not resolve \(lockScreenSymbolName): \(dynamicLoaderError())"
        )
    }

    let lockScreen = unsafeBitCast(symbol, to: LockScreenImmediate.self)
    lockScreen()
}

private func clearDynamicLoaderError() {
    _ = dlerror()
}

private func dynamicLoaderError() -> String {
    guard let error = dlerror() else {
        return "no dynamic loader error detail"
    }

    return String(cString: error)
}

private func clearBreakOverlay(_ overlay: BreakOverlayController) {
    runOnMain {
        overlay.clear()
    }
}

private func runOnMain(_ body: @escaping () -> Void) {
    if Thread.isMainThread {
        body()
    } else {
        DispatchQueue.main.sync(execute: body)
    }
}

private func runReturningOnMain<T>(_ body: @escaping () -> T) -> T {
    if Thread.isMainThread {
        return body()
    }

    var result: T?
    DispatchQueue.main.sync {
        result = body()
    }
    return result!
}

private func runThrowingOnMain(_ body: @escaping () throws -> Void) throws {
    if Thread.isMainThread {
        try body()
    } else {
        var thrownError: Error?
        DispatchQueue.main.sync {
            do {
                try body()
            } catch {
                thrownError = error
            }
        }
        if let thrownError {
            throw thrownError
        }
    }
}

private func readInitialHelloMessage() -> HelloCommand {
    if isatty(STDIN_FILENO) != 0 {
        exitAfterDirectInvocationMessage()
    }

    do {
        guard let firstLine = readLine() else {
            exitAfterDirectInvocationMessage()
        }

        let firstMessage = try parseMessage(firstLine)
        guard case .hello(let command) = firstMessage else {
            exitAfterDirectInvocationMessage()
        }

        return command
    } catch {
        exitAfterDirectInvocationMessage()
    }
}

private func runProtocolLoop(overlay: BreakOverlayController) {
    let firstMessage = readInitialHelloMessage()

    do {
        try handleHello(firstMessage)
    } catch {
        writeError(error)
        return
    }

    defer {
        clearBreakOverlay(overlay)
    }

    while let line = readLine() {
        do {
            let message = try parseMessage(line)
            switch message {
            case .hello:
                throw ProtocolError.invalidMessage
            case .preflightPermissions:
                try handlePreflightPermissions()
            case .startBreak(let command):
                try handleStartBreak(command, overlay: overlay)
                try writeCommandComplete(.startBreak)
            case .updateBreak(let command):
                handleUpdateBreak(command, overlay: overlay)
                try writeCommandComplete(.updateBreak)
            case .finishBreak(let command):
                try handleFinishBreak(command, overlay: overlay)
                try writeCommandComplete(.finishBreak)
            case .clearBreak:
                clearBreakOverlay(overlay)
                try writeCommandComplete(.clearBreak)
            case .showPreBreakWarning(let command):
                runOnMain {
                    overlay.showPreBreakWarning(
                        breakName: command.breakName,
                        startsAfterMs: command.startsAfterMs,
                        color: command.color
                    )
                }
                try writeCommandComplete(.showPreBreakWarning)
            case .clearPreBreakWarning:
                runOnMain {
                    overlay.clearPreBreakWarning()
                }
                try writeCommandComplete(.clearPreBreakWarning)
            case .pollActivity:
                try handlePollActivity(overlay: overlay)
            case .shutdown:
                clearBreakOverlay(overlay)
                try writeMessage(ShutdownCompleteMessage())
                return
            }
        } catch {
            writeError(error)
        }
    }
}

private func runHelper() {
    let overlay = BreakOverlayController()
    let protocolThread = Thread {
        runProtocolLoop(overlay: overlay)
        DispatchQueue.main.async {
            exit(EXIT_SUCCESS)
        }
    }
    protocolThread.name = "rusteyes-macos-helper-protocol"
    protocolThread.start()

    RunLoop.main.run()
}

runHelper()
