import AppKit
import AVFoundation
import Foundation
@preconcurrency import Speech

enum PrivacyPane: String, Sendable {
    case microphone
    case speech
    case location

    var settingsURL: URL? {
        switch self {
        case .microphone:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .speech:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        case .location:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices")
        }
    }
}

/// System permission helpers that never assume the caller's actor for TCC callback queues.
enum PermissionCenter {
    static func microphoneStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func speechStatus() -> SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    static func requestMicrophone() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    static func requestSpeech() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    @MainActor
    static func openSettings(_ pane: PrivacyPane) {
        guard let url = pane.settingsURL else { return }
        NSWorkspace.shared.open(url)
    }
}
