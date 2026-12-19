import AppKit
import CoreImage
import CoreMedia
import CoreText
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// One captured screen image plus where it sits on the desktop.
struct PilotFrame: @unchecked Sendable {
    let image: CGImage
    let capturedAt: Date
    let sequence: Int
    let displayID: CGDirectDisplayID
    /// The display's bounds in global CoreGraphics points (top-left origin), the space CGEvent uses.
    let displayBounds: CGRect

    /// The part of the frame inside `area` (global points), as a frame of its own.
    func cropped(to area: CGRect) -> PilotFrame {
        let visible = area.intersection(displayBounds)
        guard !visible.isNull, displayBounds.width > 0 else { return self }
        let scale = CGFloat(image.width) / displayBounds.width
        let pixels = CGRect(x: (visible.minX - displayBounds.minX) * scale, y: (visible.minY - displayBounds.minY) * scale,
                            width: visible.width * scale, height: visible.height * scale).integral
        guard let part = image.cropping(to: pixels) else { return self }
        return PilotFrame(image: part, capturedAt: capturedAt, sequence: sequence, displayID: displayID, displayBounds: visible)
    }
}

/// A frame scaled and encoded for a model, with the mapping back to screen points.
struct PilotEncodedFrame: Sendable {
    let jpeg: Data
    let pixelSize: CGSize
    let displayBounds: CGRect
    let capturedAt: Date
    let sequence: Int
    /// It shows only the window being worked in and around it, not the whole display.
    var isPart = false

    /// Maps a point in the encoded image's pixel space to global screen points.
    func screenPoint(fromImagePoint p: CGPoint) -> CGPoint {
        PilotGeometry.screenPoint(fromImagePoint: p, imageSize: pixelSize, displayBounds: displayBounds)
    }

    func imagePoint(fromScreenPoint p: CGPoint) -> CGPoint {
        PilotGeometry.imagePoint(fromScreenPoint: p, imageSize: pixelSize, displayBounds: displayBounds)
    }
}

enum PilotGeometry {
    static func screenPoint(fromImagePoint p: CGPoint, imageSize: CGSize, displayBounds: CGRect) -> CGPoint {
        guard imageSize.width > 0, imageSize.height > 0 else { return displayBounds.origin }
        let sx = displayBounds.width / imageSize.width
        let sy = displayBounds.height / imageSize.height
        let x = displayBounds.minX + min(max(p.x, 0), imageSize.width - 1) * sx
        let y = displayBounds.minY + min(max(p.y, 0), imageSize.height - 1) * sy
        return CGPoint(x: x, y: y)
    }

    static func imagePoint(fromScreenPoint p: CGPoint, imageSize: CGSize, displayBounds: CGRect) -> CGPoint {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return .zero }
        return CGPoint(
            x: (p.x - displayBounds.minX) * imageSize.width / displayBounds.width,
            y: (p.y - displayBounds.minY) * imageSize.height / displayBounds.height
        )
    }

    static func imageRect(fromScreenRect r: CGRect, imageSize: CGSize, displayBounds: CGRect) -> CGRect {
        let a = imagePoint(fromScreenPoint: r.origin, imageSize: imageSize, displayBounds: displayBounds)
        let b = imagePoint(fromScreenPoint: CGPoint(x: r.maxX, y: r.maxY), imageSize: imageSize, displayBounds: displayBounds)
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// Size to scale a display to so its longest side is at most `maxDimension`, keeping the aspect ratio.
    static func scaledSize(for size: CGSize, maxDimension: CGFloat) -> CGSize {
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else {
            return CGSize(width: size.width.rounded(), height: size.height.rounded())
        }
        let scale = maxDimension / longest
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    /// Converts a global CoreGraphics (top-left origin) rect to AppKit screen coordinates (bottom-left origin).
    @MainActor
    static func appKitRect(fromGlobal rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? rect.maxY
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    @MainActor
    static func globalRect(fromAppKit rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? rect.maxY
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    @MainActor
    static func globalPoint(fromAppKit point: CGPoint) -> CGPoint {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: point.x, y: primaryHeight - point.y)
    }

    /// The display under the mouse pointer.
    static func displayUnderMouse() -> CGDirectDisplayID {
        let location = CGEvent(source: nil)?.location ?? .zero
        var displayID: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(location, 1, &displayID, &count) == .success, count > 0 {
            return displayID
        }
        return CGMainDisplayID()
    }
}

enum PilotCaptureError: LocalizedError {
    case permissionDenied
    case noDisplay
    case noFrame

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Skyfall needs Screen Recording permission. Turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen Skyfall."
        case .noDisplay: "Couldn't find a display to watch."
        case .noFrame: "The screen hasn't produced a frame yet."
        }
    }
}

/// Keeps a live ScreenCaptureKit stream of one display and always holds the newest frame, so the
/// pilot never waits for a screenshot. It also tracks when the screen last changed, which lets the
/// session wait for the UI to settle after an action instead of sleeping a fixed time.
final class PilotScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var stream: SCStream?
    private var latestBuffer: CVPixelBuffer?
    private var latestAt: Date = .distantPast
    private var lastChangeAt: Date = .distantPast
    private var lastChangeRects: [CGRect] = []
    /// Recent meaningful changes (frame pixels) with when they happened, for checking actions.
    private var changeLog: [(rects: [CGRect], at: Date)] = []
    private var ignoredPixelRects: [CGRect] = []
    private var captureScale: CGFloat = 1
    private var animationTracker = PilotAnimationTracker()
    /// Coarse brightness of the previous frame (sample queue only), to see what really changed
    /// inside the huge "everything changed" areas some browsers report.
    private var previousGrid: [Float] = []
    private var captureSize: CGSize = .zero

    /// Screen areas (global points) whose changes don't count, like Pilot's own animated capsule:
    /// ScreenCaptureKit leaves excluded windows out of the image but still reports them as damage.
    func setIgnoredRegions(_ rects: [CGRect]) {
        lock.withLock {
            let origin = displayBounds.origin
            let scale = captureScale
            ignoredPixelRects = rects.map {
                CGRect(x: ($0.minX - origin.x) * scale, y: ($0.minY - origin.y) * scale, width: $0.width * scale, height: $0.height * scale)
            }
        }
    }

    /// Where the screen last changed (frame pixels), for debugging slow settles.
    var lastChangeDescription: String {
        lock.withLock {
            lastChangeRects.prefix(3).map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" }.joined(separator: "; ")
        }
    }
    private var sequence = 0
    private var displayID: CGDirectDisplayID = 0
    private var displayBounds: CGRect = .zero
    private var excludedWindowIDs: [CGWindowID] = []
    private var frameWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    private let sampleQueue = DispatchQueue(label: "skyfall.capture", qos: .userInteractive)

    /// Frames per second while the screen is changing. ScreenCaptureKit sends nothing when it's still.
    var framesPerSecond: Int = 10

    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return stream != nil
    }

    var currentDisplayBounds: CGRect {
        lock.lock(); defer { lock.unlock() }
        return displayBounds
    }

    var secondsSinceLastChange: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastChangeAt)
    }

    /// Seconds since something sizeable changed, leaving out the small things that keep moving.
    var secondsSinceBigChange: TimeInterval {
        lock.withLock {
            let small = captureSize.width * captureSize.height * Self.smallChangeShare
            let last = changeLog.last { Self.area($0.rects) >= small }?.at ?? .distantPast
            return Date().timeIntervalSince(last)
        }
    }

    var latestSequence: Int {
        lock.lock(); defer { lock.unlock() }
        return sequence
    }

    /// Starts (or restarts) capturing `display`, leaving out the given windows (the pilot's own overlays).
    func start(display requested: CGDirectDisplayID? = nil, excluding windowIDs: [CGWindowID]) async throws {
        guard Self.hasPermission() else { throw PilotCaptureError.permissionDenied }
        await stop()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw PilotCaptureError.permissionDenied
        }
        let target = requested ?? PilotGeometry.displayUnderMouse()
        guard let display = content.displays.first(where: { $0.displayID == target }) ?? content.displays.first else {
            throw PilotCaptureError.noDisplay
        }
        let excluded = content.windows.filter { windowIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        let bounds = CGDisplayBounds(display.displayID)
        let applied = excluded.map(\.windowID)

        let configuration = SCStreamConfiguration()
        // Capture at 1x points: plenty for a model, and much cheaper than Retina pixels.
        let size = PilotGeometry.scaledSize(for: bounds.size, maxDimension: 1920)
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, framesPerSecond)))
        // Each frame waiting in the queue is a full-screen surface of about 8 MB; three is the fewest that keeps up.
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        // Pilot has its own cursor; leaving the real pointer out keeps its movement from
        // counting as "the screen changed".
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.scalesToFit = true

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()

        lock.withLock {
            self.stream = stream
            self.displayID = display.displayID
            self.displayBounds = bounds
            self.captureScale = bounds.width > 0 ? size.width / bounds.width : 1
            self.captureSize = size
            self.animationTracker = PilotAnimationTracker()
            self.excludedWindowIDs = applied
        }
    }

    /// Re-applies the window exclusion list (for overlay windows created after the stream started).
    func updateExcludedWindows(_ windowIDs: [CGWindowID]) async {
        let (stream, displayID, unchanged) = lock.withLock {
            (self.stream, self.displayID, Set(windowIDs) == Set(excludedWindowIDs))
        }
        // `excludedWindowIDs` holds the windows actually found and applied, so a window that wasn't
        // listed yet when capture started gets retried here.
        guard let stream, !unchanged else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
        let excluded = content.windows.filter { windowIDs.contains($0.windowID) }
        try? await stream.updateContentFilter(SCContentFilter(display: display, excludingWindows: excluded))
        lock.withLock { excludedWindowIDs = excluded.map(\.windowID) }
    }

    func stop() async {
        let (stream, waiters) = lock.withLock {
            let pair = (self.stream, frameWaiters)
            self.stream = nil
            latestBuffer = nil
            frameWaiters = []
            // Nothing from this run is needed by the next one.
            changeLog = []
            previousGrid = []
            animationTracker = PilotAnimationTracker()
            return pair
        }
        waiters.forEach { $0.1.resume() }
        if let stream {
            try? await stream.stopCapture()
        }
    }

    // MARK: Frames

    /// The newest frame, or nil if none has arrived yet.
    func latestFrame() -> PilotFrame? {
        lock.lock()
        guard let buffer = latestBuffer else { lock.unlock(); return nil }
        let at = latestAt
        let seq = sequence
        let id = displayID
        let bounds = displayBounds
        lock.unlock()
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = ciContext.createCGImage(image, from: image.extent) else { return nil }
        return PilotFrame(image: cg, capturedAt: at, sequence: seq, displayID: id, displayBounds: bounds)
    }

    /// Waits until a frame newer than `sequence` arrives, or the timeout passes.
    func waitForFrame(after sequence: Int, timeout: Duration) async {
        let deadline = ContinuousClock.now + timeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard let self else { continuation.resume(); return }
                    self.lock.lock()
                    if self.sequence > sequence || self.stream == nil {
                        self.lock.unlock()
                        continuation.resume()
                        return
                    }
                    self.frameWaiters.append((sequence, continuation))
                    self.lock.unlock()
                }
            }
            group.addTask {
                try? await Task.sleep(until: deadline, clock: .continuous)
            }
            await group.next()
            group.cancelAll()
            // Release a still-pending waiter so the group can finish.
            let pending = self.lock.withLock {
                let all = self.frameWaiters
                self.frameWaiters = []
                return all
            }
            pending.forEach { $0.1.resume() }
        }
    }

    /// Everything that changed on screen since `date`, in global points.
    func changes(since date: Date) -> [CGRect] {
        lock.withLock {
            let scale = captureScale > 0 ? captureScale : 1
            let origin = displayBounds.origin
            return changeLog.filter { $0.at > date }.flatMap(\.rects).map {
                CGRect(x: origin.x + $0.minX / scale, y: origin.y + $0.minY / scale, width: $0.width / scale, height: $0.height / scale)
            }
        }
    }

    /// Whether a global point lies inside a playing video: a large area that has changed in
    /// nearly every frame for a while. A chess board's clock or a highlighted square doesn't
    /// count, so actions there are still checked.
    func isAnimating(atGlobal point: CGPoint) -> Bool {
        lock.withLock {
            let scale = captureScale > 0 ? captureScale : 1
            let x = (point.x - displayBounds.minX) * scale, y = (point.y - displayBounds.minY) * scale
            return animationTracker.isInLargeSteadyArea(CGPoint(x: x, y: y), frameSize: captureSize)
        }
    }

    /// How much of the screen is a playing video or other constant motion (0–1).
    var steadilyChangingFraction: Double {
        lock.withLock { animationTracker.steadilyChangingFraction }
    }

    var currentDisplayArea: CGFloat {
        lock.withLock { displayBounds.width * displayBounds.height }
    }

    /// Whether the screen has changed since `date`.
    func changed(since date: Date) -> Bool {
        lock.withLock { lastChangeAt > date }
    }

    /// Whether more has changed since `date` than a button lighting up or a ring around a field. What was
    /// moving all along doesn't count.
    func hasChangedMuch(since date: Date, share: CGFloat = 0.006) -> Bool {
        lock.withLock {
            let steady = steadyCells(endingAt: date.addingTimeInterval(-0.05))
            let area = changeLog.filter { $0.at > date }.map { entry in Self.area(entry.rects.filter { !Self.cellsOf($0, frameSize: captureSize).isSubset(of: steady) }) }.max() ?? 0
            return area >= captureSize.width * captureSize.height * share
        }
    }

    /// Waits until the screen changes after `date`, up to `timeout`. Returns whether it did.
    func waitForChange(since date: Date, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        while clock.now - start < timeout {
            if lock.withLock({ lastChangeAt > date }) { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return lock.withLock { lastChangeAt > date }
    }

    /// Waits until the screen has been still for `quiet`, up to `timeout`. Returns how long it waited.
    /// Areas that were already moving steadily before the wait (a carousel, a page that keeps
    /// repainting, a video) don't count: only new changes elsewhere keep it waiting.
    @discardableResult
    func waitUntilSettled(quiet: Duration = .milliseconds(140), timeout: Duration = .milliseconds(1500)) async -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        let quietSeconds = Double(quiet.components.seconds) + Double(quiet.components.attoseconds) / 1e18
        let began = Date()
        let steady = lock.withLock { steadyCells(endingAt: began.addingTimeInterval(-0.3)) }
        while clock.now - start < timeout {
            if Task.isCancelled { break }
            // Once the first reaction is over, small leftovers (a caret, a button's glow, a month
            // strip fading) don't hold things up.
            let ignoreSmall = clock.now - start > .milliseconds(250)
            let sinceChange: TimeInterval = lock.withLock {
                let small = captureSize.width * captureSize.height * Self.smallChangeShare
                let last = changeLog.last(where: { entry in
                    if ignoreSmall, Self.area(entry.rects) < small { return false }
                    return steady.isEmpty || entry.rects.contains { !Self.cellsOf($0, frameSize: captureSize).isSubset(of: steady) }
                })?.at ?? .distantPast
                return Date().timeIntervalSince(last)
            }
            if sinceChange >= quietSeconds { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return clock.now - start
    }

    /// Changes covering less of the screen than this are too small to wait for.
    static let smallChangeShare: CGFloat = 0.015

    static func area(_ rects: [CGRect]) -> CGFloat {
        rects.reduce(0) { $0 + $1.width * $1.height }
    }

    /// Whether anything worth a new screenshot changed since `date`: not just a blinking caret.
    func changedNoticeably(since date: Date) -> Bool {
        lock.withLock {
            let least = captureSize.width * captureSize.height * 0.005
            return changeLog.contains { $0.at > date && Self.area($0.rects) >= least }
        }
    }

    /// How much of the screen has changed at least once since `date` (0–1).
    func changedFraction(since date: Date) -> Double {
        lock.withLock {
            var cells = Set<Int>()
            for entry in changeLog where entry.at > date {
                for rect in entry.rects { cells.formUnion(Self.cellsOf(rect, frameSize: captureSize)) }
            }
            return Double(cells.count) / Double(PilotAnimationTracker.columns * PilotAnimationTracker.rows)
        }
    }

    private static func cellsOf(_ rect: CGRect, frameSize: CGSize) -> Set<Int> {
        PilotAnimationTracker.cells(for: rect, frameSize: frameSize)
    }

    /// Grid cells that changed in each of three back-to-back 0.8 s spans before `end`: steady
    /// motion, not a one-off burst like a page loading. Call with the lock held.
    private func steadyCells(endingAt end: Date) -> Set<Int> {
        var result: Set<Int>?
        for index in 0..<3 {
            let from = end.addingTimeInterval(-2.4 + 0.8 * Double(index))
            let to = from.addingTimeInterval(0.8)
            var cells = Set<Int>()
            for entry in changeLog where entry.at > from && entry.at <= to {
                for rect in entry.rects { cells.formUnion(Self.cellsOf(rect, frameSize: captureSize)) }
            }
            result = result.map { $0.intersection(cells) } ?? cells
            if result?.isEmpty == true { return [] }
        }
        // Motion over (nearly) the whole screen isn't background; that's the screen changing.
        let all = PilotAnimationTracker.columns * PilotAnimationTracker.rows
        guard let steady = result, steady.count < all * 9 / 10 else { return [] }
        return steady
    }

    /// A one-off screenshot, used when the live stream isn't running.
    static func screenshot(display requested: CGDirectDisplayID? = nil, excluding windowIDs: [CGWindowID]) async throws -> PilotFrame {
        guard hasPermission() else { throw PilotCaptureError.permissionDenied }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let target = requested ?? PilotGeometry.displayUnderMouse()
        guard let display = content.displays.first(where: { $0.displayID == target }) ?? content.displays.first else {
            throw PilotCaptureError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { windowIDs.contains($0.windowID) })
        let bounds = CGDisplayBounds(display.displayID)
        let configuration = SCStreamConfiguration()
        let size = PilotGeometry.scaledSize(for: bounds.size, maxDimension: 1920)
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return PilotFrame(image: image, capturedAt: Date(), sequence: 0, displayID: display.displayID, displayBounds: bounds)
    }

    /// A close-up of `area` (global points) at the display's full sharpness.
    static func closeUp(of area: CGRect, display id: CGDirectDisplayID, excluding windowIDs: [CGWindowID], maxDimension: CGFloat) async throws -> PilotFrame {
        guard hasPermission() else { throw PilotCaptureError.permissionDenied }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { throw PilotCaptureError.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { windowIDs.contains($0.windowID) })
        let bounds = CGDisplayBounds(display.displayID)
        let visible = area.intersection(bounds)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { throw PilotCaptureError.noFrame }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = visible.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        let scale = CGFloat(filter.pointPixelScale)
        let size = PilotGeometry.scaledSize(for: CGSize(width: visible.width * scale, height: visible.height * scale), maxDimension: maxDimension)
        configuration.width = max(1, Int(size.width))
        configuration.height = max(1, Int(size.height))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return PilotFrame(image: image, capturedAt: Date(), sequence: 0, displayID: display.displayID, displayBounds: visible)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        // `.idle` means nothing changed; only `.complete` frames carry new pixels.
        guard status == .complete, let pixelBuffer = sampleBuffer.imageBuffer else { return }
        var dirty = (info[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) } ?? []
        let reportedNothing = dirty.isEmpty
        // Some browsers (Phi, Chrome) report their whole page as changed when only a small
        // animation moved. Compare actual pixels and keep only the parts that really changed.
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        var grid: [Float] = []
        if CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess {
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                grid = PilotChangeGrid.luma(base.assumingMemoryBound(to: UInt8.self), width: width, height: height, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }
        if !grid.isEmpty, grid.count == previousGrid.count {
            let frameSize = CGSize(width: width, height: height)
            let changedCells = PilotChangeGrid.changedCells(previousGrid, grid)
            dirty = dirty.flatMap { PilotChangeGrid.refine($0, changedCells: changedCells, frameSize: frameSize) }
        }
        if !grid.isEmpty { previousGrid = grid }
        let now = Date()
        lock.lock()
        let ignored = ignoredPixelRects
        let candidates = dirty.filter { rect in
            Self.isMeaningfulChange(rect) && !ignored.contains { $0.contains(rect) }
        }
        // Spinners, video, a blinking badge: areas that change in almost every frame don't count
        // as "the screen is still changing", or waits would always run to their limit.
        animationTracker.record(candidates, frameSize: captureSize)
        let meaningful = candidates.filter { !animationTracker.isAnimating($0, frameSize: captureSize) }
        // No dirty-rect info at all means "everything may have changed".
        let changed = reportedNothing || !meaningful.isEmpty
        if changed {
            lastChangeRects = meaningful
            // No dirty-rect info means "everything may have changed".
            changeLog.append((meaningful.isEmpty ? [CGRect(origin: .zero, size: captureSize)] : meaningful, now))
            if changeLog.count > 120 { changeLog.removeFirst(changeLog.count - 120) }
        }
        latestBuffer = pixelBuffer
        latestAt = now
        sequence += 1
        if changed { lastChangeAt = now }
        let seq = sequence
        let ready = frameWaiters.filter { $0.0 < seq }
        frameWaiters.removeAll { $0.0 < seq }
        lock.unlock()
        ready.forEach { $0.1.resume() }
    }

    /// A blinking text caret, a ticking menu-bar clock or a spinner shouldn't count as the screen
    /// still changing, or every "wait until settled" would run to its timeout.
    static func isMeaningfulChange(_ rect: CGRect) -> Bool {
        // Frame pixels: the menu bar is roughly the top 30.
        if rect.maxY <= 30 { return false }
        let area = rect.width * rect.height
        if area < 900 { return false }
        // Thin slivers (carets, progress lines).
        if min(rect.width, rect.height) < 5 { return false }
        return true
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if self.stream === stream { self.stream = nil }
        let waiters = frameWaiters
        frameWaiters = []
        lock.unlock()
        waiters.forEach { $0.1.resume() }
    }
}

// MARK: - Encoding

enum PilotFrameEncoder {
    /// An element to number on the screenshot (frame in global points).
    struct Mark: Sendable {
        var id: Int
        var frame: CGRect
        var selected: Bool = false
    }

    /// Scales a frame so its longest side is `maxDimension`, numbers `marks` on it, and
    /// JPEG-encodes it.
    static func encode(_ frame: PilotFrame, maxDimension: CGFloat = 1024, quality: Double = 0.6, marks: [Mark] = []) -> PilotEncodedFrame? {
        let source = CGSize(width: frame.image.width, height: frame.image.height)
        let target = PilotGeometry.scaledSize(for: source, maxDimension: maxDimension)
        let image: CGImage
        if target == source && marks.isEmpty {
            image = frame.image
        } else {
            guard let scaled = scale(frame.image, to: target, marks: marks, displayBounds: frame.displayBounds) else { return nil }
            image = scaled
        }
        guard let jpeg = jpegData(image, quality: quality) else { return nil }
        return PilotEncodedFrame(
            jpeg: jpeg,
            pixelSize: CGSize(width: image.width, height: image.height),
            displayBounds: frame.displayBounds,
            capturedAt: frame.capturedAt,
            sequence: frame.sequence
        )
    }

    static func scale(_ image: CGImage, to size: CGSize, marks: [Mark] = [], displayBounds: CGRect = .zero) -> CGImage? {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if !marks.isEmpty, displayBounds.width > 0 {
            drawMarks(marks, in: context, imageSize: size, displayBounds: displayBounds)
        }
        return context.makeImage()
    }

    /// Small numbered tags at each element's top-left corner, with a faint outline. Selected
    /// elements get a green tag so the active tool stands out.
    static func drawMarks(_ marks: [Mark], in context: CGContext, imageSize: CGSize, displayBounds: CGRect) {
        let sx = imageSize.width / displayBounds.width
        let sy = imageSize.height / displayBounds.height
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 10, nil)
        let blue = CGColor(red: 0.12, green: 0.38, blue: 0.95, alpha: 0.88)
        let green = CGColor(red: 0.05, green: 0.6, blue: 0.3, alpha: 0.92)
        for mark in marks {
            // Image coordinates (top-left origin), then flipped for CoreGraphics.
            let rect = CGRect(
                x: (mark.frame.minX - displayBounds.minX) * sx,
                y: (mark.frame.minY - displayBounds.minY) * sy,
                width: mark.frame.width * sx,
                height: mark.frame.height * sy
            )
            guard rect.maxX > 0, rect.maxY > 0, rect.minX < imageSize.width, rect.minY < imageSize.height else { continue }
            let flipped = CGRect(x: rect.minX, y: imageSize.height - rect.maxY, width: rect.width, height: rect.height)
            context.setStrokeColor(mark.selected ? green : blue.copy(alpha: 0.45)!)
            context.setLineWidth(mark.selected ? 1.5 : 0.8)
            context.stroke(flipped)

            let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary
            guard let text = CFAttributedStringCreate(nil, "\(mark.id)" as CFString, attributes) else { continue }
            let line = CTLineCreateWithAttributedString(text)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let tagWidth = bounds.width + 6, tagHeight: CGFloat = 12
            let tagX = max(0, min(rect.minX, imageSize.width - tagWidth))
            let tagTop = max(0, rect.minY)
            let tag = CGRect(x: tagX, y: imageSize.height - tagTop - tagHeight, width: tagWidth, height: tagHeight)
            context.setFillColor(mark.selected ? green : blue)
            context.addPath(CGPath(roundedRect: tag, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: tag.minX + 3 - bounds.minX, y: tag.minY + 2.5)
            CTLineDraw(line, context)
        }
    }

    static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}


// MARK: - Animated areas

/// A coarse brightness grid of a frame, used to tell real changes from browsers reporting their
/// whole page as changed.
enum PilotChangeGrid {
    static let columns = 32
    static let rows = 20
    /// Dirty areas bigger than this share of the frame get checked against real pixels.
    static let bigShare: CGFloat = 0.2
    /// Mean brightness change (0–255) that counts as a real change for a cell.
    static let threshold: Float = 1.2

    /// Mean brightness per cell of a BGRA frame, from a 6×6 sample of each cell.
    static func luma(_ bytes: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> [Float] {
        guard width >= columns, height >= rows else { return [] }
        var grid = [Float](repeating: 0, count: columns * rows)
        let samples = 6
        for row in 0..<rows {
            for column in 0..<columns {
                var total = 0
                for sy in 0..<samples {
                    let y = (row * height + (sy * 2 + 1) * height / (samples * 2)) / rows
                    let line = bytes + min(y, height - 1) * bytesPerRow
                    for sx in 0..<samples {
                        let x = (column * width + (sx * 2 + 1) * width / (samples * 2)) / columns
                        let pixel = line + min(x, width - 1) * 4
                        total += Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])
                    }
                }
                grid[row * columns + column] = Float(total) / Float(samples * samples * 3)
            }
        }
        return grid
    }

    static func changedCells(_ old: [Float], _ new: [Float]) -> Set<Int> {
        var cells = Set<Int>()
        for index in old.indices where abs(old[index] - new[index]) > threshold { cells.insert(index) }
        return cells
    }

    /// A big dirty area becomes just the cells inside it that really changed (none if nothing
    /// did). Small areas are kept as they are: a caret or a checkbox is too small to sample.
    static func refine(_ rect: CGRect, changedCells: Set<Int>, frameSize: CGSize) -> [CGRect] {
        guard frameSize.width > 0, frameSize.height > 0,
              rect.width * rect.height > frameSize.width * frameSize.height * bigShare else { return [rect] }
        let cellWidth = frameSize.width / CGFloat(columns), cellHeight = frameSize.height / CGFloat(rows)
        return changedCells.compactMap { index -> CGRect? in
            let cell = CGRect(x: CGFloat(index % columns) * cellWidth, y: CGFloat(index / columns) * cellHeight, width: cellWidth, height: cellHeight)
            let part = cell.intersection(rect)
            return part.isNull || part.isEmpty ? nil : part
        }
    }
}

/// Remembers which parts of the screen keep changing frame after frame (a spinner, a playing
/// video, an animated sidebar). A change only inside those areas doesn't count as the screen
/// still changing. Uses a coarse grid over the last 30 changed frames.
struct PilotAnimationTracker {
    static let columns = 16
    static let rows = 10
    static let window = 30
    /// A cell counts as animating once it changed in this many of the last `window` frames.
    static let threshold = 18
    /// Big areas (a playing video) need to change in nearly every frame to count, so a page that
    /// loads in a few big repaints still counts as the screen changing.
    static let bigThreshold = 26

    private var history: [Set<Int>] = []
    private var counts = [Int](repeating: 0, count: columns * rows)

    static func cells(for rect: CGRect, frameSize: CGSize) -> Set<Int> {
        guard frameSize.width > 0, frameSize.height > 0 else { return [] }
        let cellWidth = frameSize.width / CGFloat(columns)
        let cellHeight = frameSize.height / CGFloat(rows)
        let minColumn = max(0, Int(rect.minX / cellWidth)), maxColumn = min(columns - 1, Int((rect.maxX - 1) / cellWidth))
        let minRow = max(0, Int(rect.minY / cellHeight)), maxRow = min(rows - 1, Int((rect.maxY - 1) / cellHeight))
        guard minColumn <= maxColumn, minRow <= maxRow else { return [] }
        var result = Set<Int>()
        for row in minRow...maxRow {
            for column in minColumn...maxColumn { result.insert(row * columns + column) }
        }
        return result
    }

    mutating func record(_ rects: [CGRect], frameSize: CGSize) {
        guard !rects.isEmpty else { return }
        var touched = Set<Int>()
        for rect in rects { touched.formUnion(Self.cells(for: rect, frameSize: frameSize)) }
        history.append(touched)
        touched.forEach { counts[$0] += 1 }
        if history.count > Self.window {
            history.removeFirst().forEach { counts[$0] -= 1 }
        }
    }

    /// True when every grid cell this change touches has been changing constantly.
    func isAnimating(_ rect: CGRect, frameSize: CGSize) -> Bool {
        guard history.count >= 10 else { return false }
        let cells = Self.cells(for: rect, frameSize: frameSize)
        guard !cells.isEmpty else { return false }
        if cells.count <= (Self.columns * Self.rows) / 6 {
            return cells.allSatisfy { counts[$0] >= Self.threshold }
        }
        // A big area: a playing video counts once it has changed in nearly every one of a full
        // window of frames. A change across (almost) the whole screen, a new page, always counts.
        guard history.count >= Self.window, cells.count < (Self.columns * Self.rows) * 9 / 10 else { return false }
        return cells.allSatisfy { counts[$0] >= Self.bigThreshold }
    }

    /// Whether `point` is in a cell that changed in nearly every frame and belongs to a block of
    /// such cells covering at least 6% of the screen (about a small video player).
    func isInLargeSteadyArea(_ point: CGPoint, frameSize: CGSize) -> Bool {
        guard history.count >= Self.window else { return false }
        let start = Self.cells(for: CGRect(x: point.x, y: point.y, width: 1, height: 1), frameSize: frameSize)
        guard let first = start.first, counts[first] >= Self.bigThreshold else { return false }
        // Flood-fill the steady block around the point.
        var seen: Set<Int> = [first]
        var queue = [first]
        while let cell = queue.popLast() {
            let row = cell / Self.columns, column = cell % Self.columns
            for (dr, dc) in [(0, 1), (0, -1), (1, 0), (-1, 0)] {
                let r = row + dr, c = column + dc
                guard r >= 0, r < Self.rows, c >= 0, c < Self.columns else { continue }
                let next = r * Self.columns + c
                if !seen.contains(next), counts[next] >= Self.bigThreshold {
                    seen.insert(next)
                    queue.append(next)
                }
            }
        }
        return Double(seen.count) >= Double(Self.columns * Self.rows) * 0.06
    }

    /// How much of the screen keeps changing in nearly every frame (0–1): a playing video.
    var steadilyChangingFraction: Double {
        guard history.count >= Self.window else { return 0 }
        return Double(counts.filter { $0 >= Self.bigThreshold }.count) / Double(Self.columns * Self.rows)
    }
}


// MARK: - Action checks

/// Pure checks of what an action should have changed on screen.
enum PilotActionCheck {
    /// A click worked if something changed near it, a big part of the screen changed (a new
    /// page or view), or keyboard focus moved.
    static func clickHadEffect(at point: CGPoint, changes: [CGRect], screenArea: CGFloat, focusChanged: Bool) -> Bool {
        if focusChanged { return true }
        let near = CGRect(x: point.x - 160, y: point.y - 160, width: 320, height: 320)
        if changes.contains(where: { $0.intersects(near) }) { return true }
        let area = changes.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
        return screenArea > 0 && area >= screenArea * 0.05
    }

    /// A drag worked if something changed along its path (a stroke drew, a thing moved, a
    /// selection or a window edge changed), not just somewhere else on screen.
    static func dragHadEffect(from start: CGPoint, to end: CGPoint, changes: [CGRect]) -> Bool {
        dragHadEffect(along: [start, end], changes: changes)
    }

    /// The same for a whole path. Also passes when the change fills much of the path's box: a
    /// shape tool draws a rectangle or oval inside the box from the first point to the last, and
    /// moving or resizing something changes its whole area rather than a line.
    static func dragHadEffect(along path: [CGPoint], changes: [CGRect]) -> Bool {
        guard path.count >= 2, !changes.isEmpty else { return false }
        var samples = 0
        var hits = 0
        for (a, b) in zip(path, path.dropFirst()) {
            let length = hypot(b.x - a.x, b.y - a.y)
            let count = max(1, Int(length / 30))
            for index in 0..<count {
                let t = CGFloat(index) / CGFloat(count)
                let point = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                let probe = CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28)
                samples += 1
                if changes.contains(where: { $0.intersects(probe) }) { hits += 1 }
            }
        }
        // Most of the path should show a change.
        if hits * 2 >= samples { return true }
        let xs = path.map(\.x), ys = path.map(\.y)
        let box = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!).insetBy(dx: -14, dy: -14)
        let covered = changes.reduce(CGFloat(0)) { total, rect in
            let overlap = rect.intersection(box)
            return overlap.isNull ? total : total + overlap.width * overlap.height
        }
        return covered >= box.width * box.height * 0.3
    }
}
