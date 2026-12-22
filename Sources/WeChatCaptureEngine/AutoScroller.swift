import AppKit
import CoreGraphics
import Foundation
import WeChatForAgentCore

/// Safety-first macOS automatic upward scroller for WeChat chat panes.
/// Isolated to `@MainActor` so global monitors and scroll bursts share state race-free.
/// Automatically calibrates wheel direction for macOS Natural Scrolling and halts immediately
/// on any mouse movement, click, key press, or explicit cancel.
@MainActor
public final class AutoScroller {
    public struct StepContext: Sendable {
        public let windowFrame: CGRect
        public let paneLeft: Double
        public let paneRight: Double
        public let inputFloor: Double

        public init(windowFrame: CGRect, paneLeft: Double, paneRight: Double = 1.0, inputFloor: Double) {
            self.windowFrame = windowFrame
            self.paneLeft = paneLeft
            self.paneRight = paneRight
            self.inputFloor = inputFloor
        }

        /// Quartz top-left global screen point squarely inside the chat messages canvas
        /// (bounded by `[paneLeft, paneRight]` so an open right-side drawer is never targeted).
        public var scrollPoint: CGPoint {
            let clampedRight = max(paneLeft + 0.15, min(1.0, paneRight))
            let paneCenterRatio = paneLeft + (clampedRight - paneLeft) * 0.50
            let chatTopRatio = 0.16
            let chatBottomRatio = max(chatTopRatio + 0.15, 1.0 - inputFloor - 0.06)
            let midYRatio = (chatTopRatio + chatBottomRatio) / 2.0
            return CGPoint(
                x: windowFrame.minX + windowFrame.width * paneCenterRatio,
                y: windowFrame.minY + windowFrame.height * midYRatio
            )
        }

        /// Scroll distance in pixels (~50% of visible message height) to guarantee ~50% overlap for stitching,
        /// scaling cleanly down to 80px on compact/short windows.
        public var stepScrollPixels: Int32 {
            let visibleChatRatio = max(0.25, 0.875 - inputFloor)
            let visibleHeightPx = Double(windowFrame.height) * visibleChatRatio
            return Int32(max(80.0, min(520.0, visibleHeightPx * 0.50)))
        }

        /// Fast downward jump distance (~1.4x visible message height) for snapping to the latest messages
        /// at the bottom of a scrolled-up WeChat chat before starting upward capture.
        public var bottomSeekStepPixels: Int32 {
            let visibleChatRatio = max(0.25, 0.875 - inputFloor)
            let visibleHeightPx = Double(windowFrame.height) * visibleChatRatio
            return Int32(max(420.0, min(1600.0, visibleHeightPx * 1.45)))
        }
    }

    public enum BottomSeekDirectionOutcome: Equatable, Sendable {
        case movedDown
        case movedUpFlippedSign
        case movedUnknown
        case unchanged
    }

    private final class MonitorBag: @unchecked Sendable {
        var monitors: [Any] = []

        func removeAll() {
            guard !monitors.isEmpty else { return }
            if Thread.isMainThread {
                performRemoveOnMain()
            } else {
                DispatchQueue.main.async {
                    self.performRemoveOnMain()
                }
            }
        }

        private func performRemoveOnMain() {
            let toRemove = monitors
            monitors.removeAll()
            for monitor in toRemove {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    public static let syntheticEventTag: Int64 = 0x5243_5741 // 'RCWA'

    private let monitorBag = MonitorBag()
    private var userIntervenedFlag = false
    private var cancelFlag = false
    private var anchorPoint: CGPoint?
    private var savedOriginalCursorQuartz: CGPoint?
    private var suppressMoveMonitorUntil: TimeInterval = 0
    public private(set) var isInvertedSign = false
    public private(set) var hasCalibratedDirection = false
    private var hasRetriedFlippedSign = false

    public init() {}

    deinit {
        monitorBag.removeAll()
    }

    public func resetForSession() {
        isInvertedSign = false
        hasCalibratedDirection = false
        hasRetriedFlippedSign = false
        userIntervenedFlag = false
        cancelFlag = false
        anchorPoint = nil
        savedOriginalCursorQuartz = currentCursorQuartzPoint()
        suppressMoveMonitorUntil = 0
    }

    public func cancel() {
        cancelFlag = true
    }

    /// Clears only the single-chat cancel flag (e.g., after skipping one chat in a multi-session export)
    /// while preserving calibrated wheel direction, original cursor position, and user-intervention state.
    public func clearCancellationForNextChat() {
        cancelFlag = false
    }

    public var isCancelled: Bool { cancelFlag }
    public var didUserIntervene: Bool { userIntervenedFlag }

    /// Call with the stitcher's observed direction after a scroll step; flips wheel sign if step 1 scrolled downward.
    /// Locks calibration ONLY on verified overlap (`.up` / `.down`), never on `.gapUp`/`.gapDown` fallback guesses.
    public func observeStitchDirection(_ direction: TimelineStitcher.ScrollDirection) {
        guard !hasCalibratedDirection else { return }
        switch direction {
        case .up:
            hasCalibratedDirection = true
        case .down:
            isInvertedSign.toggle()
            hasCalibratedDirection = true
        case .initial, .unchanged, .gapUp, .gapDown:
            break
        }
    }

    /// Call with the stitcher's observed direction after a DOWNWARD bottom-seek probe.
    /// - `.down` confirms our downward wheel sign is correct and locks calibration.
    /// - `.up` means macOS scroll direction is inverted relative to our assumption -> flips sign & locks calibration.
    /// - `.gapUp`/`.gapDown` do not prematurely lock calibration (caller may inspect timestamps).
    public func observeBottomSeekStitchDirection(_ direction: TimelineStitcher.ScrollDirection) -> BottomSeekDirectionOutcome {
        switch direction {
        case .down:
            hasCalibratedDirection = true
            return .movedDown
        case .up:
            if !hasCalibratedDirection {
                isInvertedSign.toggle()
                hasCalibratedDirection = true
            }
            return .movedUpFlippedSign
        case .gapUp, .gapDown:
            return .movedUnknown
        case .initial, .unchanged:
            return .unchanged
        }
    }

    /// Explicitly flips scroll wheel sign and locks calibration when timestamp comparison proves a
    /// downward bottom-seek jump actually landed on older messages.
    public func flipSignAndLockCalibration() {
        guard !hasCalibratedDirection else { return }
        isInvertedSign.toggle()
        hasCalibratedDirection = true
    }

    /// When step 1 at the bottom of a chat produced an unchanged frame before calibration, allow one sign-flip retry.
    public func tryFlipSignForInitialProbe() -> Bool {
        guard !hasCalibratedDirection, !hasRetriedFlippedSign else { return false }
        hasRetriedFlippedSign = true
        isInvertedSign.toggle()
        return true
    }

    public func beginMonitoringUserIntervention(at scrollPoint: CGPoint, initialSuppressDuration: TimeInterval = 0.40) {
        stopMonitoringUserIntervention()
        userIntervenedFlag = false
        anchorPoint = scrollPoint
        suppressMoveMonitorUntil = ProcessInfo.processInfo.systemUptime + max(0.18, initialSuppressDuration)

        let globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return }
            if let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
                return
            }
            if event.type == .keyDown
                || event.type == .leftMouseDown
                || event.type == .rightMouseDown
                || event.type == .otherMouseDown
            {
                self.userIntervenedFlag = true
                return
            }
            if event.type == .mouseMoved {
                if ProcessInfo.processInfo.systemUptime < self.suppressMoveMonitorUntil {
                    return
                }
                guard let anchor = self.anchorPoint else { return }
                let quartzPoint = self.currentCursorQuartzPoint()
                // Tolerate minor post-click hand settling / trackpad drift while still cancelling
                // immediately on intentional pointer movement (> 65pt) or any click/key press.
                if hypot(quartzPoint.x - anchor.x, quartzPoint.y - anchor.y) > 65 {
                    self.userIntervenedFlag = true
                }
            }
        }
        if let globalMonitor {
            monitorBag.monitors.append(globalMonitor)
        }
    }

    public var isMonitoringUserIntervention: Bool { !monitorBag.monitors.isEmpty }

    /// Ensures global user-intervention monitoring is active (including on Step 0 before any scroll burst)
    /// and updates the pointer anchor & move-suppression window before posting synthetic pointer events.
    public func ensureMonitoringUserIntervention(at quartzPoint: CGPoint, suppressDuration: TimeInterval = 0.35) {
        if monitorBag.monitors.isEmpty {
            beginMonitoringUserIntervention(at: quartzPoint)
        }
        updateAnchorForSyntheticPointer(at: quartzPoint, suppressDuration: suppressDuration)
    }

    /// Updates the pointer anchor & move-suppression window before posting synthetic pointer events
    /// (e.g., Plan B right-click enrichment) so synthetic motion never self-triggers user intervention,
    /// while real human clicks or key presses still cancel immediately.
    public func updateAnchorForSyntheticPointer(at quartzPoint: CGPoint, suppressDuration: TimeInterval = 0.25) {
        anchorPoint = quartzPoint
        suppressMoveMonitorUntil = max(
            suppressMoveMonitorUntil,
            ProcessInfo.processInfo.systemUptime + max(0.05, suppressDuration)
        )
    }

    public func stopMonitoringUserIntervention() {
        monitorBag.removeAll()
        anchorPoint = nil
        suppressMoveMonitorUntil = 0
    }

    public func restoreOriginalCursorIfNeeded() {
        guard let original = savedOriginalCursorQuartz else { return }
        savedOriginalCursorQuartz = nil
        guard !userIntervenedFlag else { return }
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: original, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
    }

    /// Performs one smooth upward scroll burst inside the WeChat chat canvas (~50% viewport height).
    public func performScrollStep(context: StepContext) async -> Bool {
        let sign: Int32 = isInvertedSign ? -1 : 1
        return await performScrollBurst(
            context: context,
            totalPixels: context.stepScrollPixels,
            wheelSign: sign,
            pulses: 6,
            pulseDelayNs: 22_000_000
        )
    }

    /// Performs one smooth downward scroll burst inside the WeChat chat canvas to snap to the latest messages.
    public func performScrollDownStep(context: StepContext, pixels: Int32? = nil) async -> Bool {
        let sign: Int32 = isInvertedSign ? 1 : -1
        return await performScrollBurst(
            context: context,
            totalPixels: pixels ?? context.bottomSeekStepPixels,
            wheelSign: sign,
            pulses: 5,
            pulseDelayNs: 16_000_000
        )
    }

    /// Performs a tagged scroll burst at an explicit screen point (e.g., WeChat's left session sidebar)
    /// while preserving user-intervention detection and calibrated wheel direction.
    public func performScrollAtPoint(
        _ target: CGPoint,
        totalPixels: Int32,
        downward: Bool,
        pulses: Int = 5,
        pulseDelayNs: UInt64 = 18_000_000
    ) async -> Bool {
        let sign: Int32 = downward ? (isInvertedSign ? 1 : -1) : (isInvertedSign ? -1 : 1)
        return await performScrollBurstAtPoint(
            target: target,
            totalPixels: totalPixels,
            wheelSign: sign,
            pulses: pulses,
            pulseDelayNs: pulseDelayNs
        )
    }

    /// Performs a single tagged left-click at a screen point (e.g., selecting a chat row in WeChat's sidebar)
    /// with global mouse/key intervention protection so human input always wins immediately.
    public func performTaggedLeftClick(at target: CGPoint) async -> Bool {
        guard CaptureBoundary.hasAccessibilityPermission(), !cancelFlag, !userIntervenedFlag else { return false }

        let current = currentCursorQuartzPoint()
        let isFirstAction = monitorBag.monitors.isEmpty
        let now = ProcessInfo.processInfo.systemUptime
        if !isFirstAction, let anchor = anchorPoint, now >= suppressMoveMonitorUntil,
           hypot(current.x - anchor.x, current.y - anchor.y) > 65
        {
            userIntervenedFlag = true
            return false
        }

        ensureMonitoringUserIntervention(at: target, suppressDuration: isFirstAction ? 0.45 : 0.25)
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            move.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        if userIntervenedFlag || cancelFlag { return false }

        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left) {
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            down.post(tap: .cghidEventTap)
        }
        try? await Task.sleep(nanoseconds: 18_000_000)
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left) {
            up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            up.post(tap: .cghidEventTap)
        }
        updateAnchorForSyntheticPointer(at: target, suppressDuration: 0.16)
        return !userIntervenedFlag && !cancelFlag
    }

    private func performScrollBurst(
        context: StepContext,
        totalPixels: Int32,
        wheelSign: Int32,
        pulses: Int,
        pulseDelayNs: UInt64
    ) async -> Bool {
        await performScrollBurstAtPoint(
            target: context.scrollPoint,
            totalPixels: totalPixels,
            wheelSign: wheelSign,
            pulses: pulses,
            pulseDelayNs: pulseDelayNs
        )
    }

    private func performScrollBurstAtPoint(
        target: CGPoint,
        totalPixels: Int32,
        wheelSign: Int32,
        pulses: Int,
        pulseDelayNs: UInt64
    ) async -> Bool {
        guard CaptureBoundary.hasAccessibilityPermission(), !cancelFlag, !userIntervenedFlag else { return false }
        let safePulses = max(1, pulses)
        let perPulseBase = max(16, totalPixels / Int32(safePulses))

        let current = currentCursorQuartzPoint()
        let isFirstBurst = monitorBag.monitors.isEmpty
        let now = ProcessInfo.processInfo.systemUptime

        // On subsequent bursts, if the suppression window already elapsed and the user intentionally moved
        // the pointer away from the anchor (> 65pt), abort immediately instead of fighting the user's cursor!
        if !isFirstBurst, let anchor = anchorPoint, now >= suppressMoveMonitorUntil,
           hypot(current.x - anchor.x, current.y - anchor.y) > 65
        {
            userIntervenedFlag = true
            return false
        }

        var didWarpPointer = false
        if hypot(current.x - target.x, current.y - target.y) > 12 {
            // Suppress ONLY while our synthetic pointer warp settles (0.45s on the very first warp off the
            // dock pill for post-click hand settling; tight 0.10s on subsequent warps so user escape still works).
            let warpSuppressSec: TimeInterval = isFirstBurst ? 0.45 : 0.10
            anchorPoint = target
            suppressMoveMonitorUntil = max(suppressMoveMonitorUntil, now + warpSuppressSec)
            if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) {
                move.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                move.post(tap: .cghidEventTap)
            }
            didWarpPointer = true
            // Brief settle so WindowServer updates the live cursor position before the first scroll pulse
            // lands on the WeChat chat canvas (rather than staying over the dock pill / header bar).
            try? await Task.sleep(nanoseconds: 18_000_000)
            if userIntervenedFlag || cancelFlag { return false }
            let settledPos = currentCursorQuartzPoint()
            if hypot(settledPos.x - target.x, settledPos.y - target.y) <= 40 {
                anchorPoint = settledPos
            }
        } else if isFirstBurst {
            anchorPoint = current
        }

        if monitorBag.monitors.isEmpty {
            beginMonitoringUserIntervention(at: anchorPoint ?? target, initialSuppressDuration: 0.45)
        }

        for _ in 0..<safePulses {
            if userIntervenedFlag || cancelFlag { return false }
            if let scrollEvent = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: wheelSign * perPulseBase,
                wheel2: 0,
                wheel3: 0
            ) {
                scrollEvent.location = target
                scrollEvent.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
                scrollEvent.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: pulseDelayNs)
        }
        // Only keep a brief tail suppression when we actually warped the cursor on this burst so fast
        // multi-step loops (`fastJumpToBottom`) remain immediately interruptible by intentional mouse escape.
        if didWarpPointer {
            suppressMoveMonitorUntil = max(
                suppressMoveMonitorUntil,
                ProcessInfo.processInfo.systemUptime + (isFirstBurst ? 0.12 : 0.05)
            )
        }
        return !userIntervenedFlag && !cancelFlag
    }

    private func currentCursorQuartzPoint() -> CGPoint {
        let loc = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: loc.x, y: primaryHeight - loc.y)
    }
}
