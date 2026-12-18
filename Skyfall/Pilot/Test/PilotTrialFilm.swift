import CoreMedia
import Foundation
import ScreenCaptureKit

/// Films the screen during a test run, so that how it looked can be judged afterwards too.
final class PilotTrialFilm: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private(set) var began: Date?

    func start(_ file: URL, display id: CGDirectDisplayID) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true), let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first else { return }
        let configuration = SCStreamConfiguration()
        let scale = min(1, 1280 / Double(display.width))
        configuration.width = Int(Double(display.width) * scale) / 2 * 2
        configuration.height = Int(Double(display.height) * scale) / 2 * 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 12)
        configuration.showsCursor = false
        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = file
        recording.outputFileType = .mp4
        let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: nil)
        do {
            try stream.addRecordingOutput(SCRecordingOutput(configuration: recording, delegate: self))
            try await stream.startCapture()
            self.stream = stream
            began = Date()
        } catch { self.stream = nil }
    }

    func stop() async {
        try? await stream?.stopCapture()
        stream = nil
    }
}
