import CryptoKit
import Foundation
import Observation
import Synchronization
import os

enum ParakeetDownloadError: LocalizedError {
    case server(Int)
    case damaged

    var errorDescription: String? {
        switch self {
        case .server(let status): return "The model host answered with an error (\(status))."
        case .damaged: return "The download was damaged. Try again."
        }
    }
}

/// The Parakeet model on this Mac: absent, arriving, or ready. Only this store touches its files.
@MainActor
@Observable
final class ParakeetModelStore {
    static let shared = ParakeetModelStore()

    enum Phase: Equatable {
        case absent
        case downloading(fraction: Double)
        /// The first load compiles the model for this Mac's Neural Engine, which takes a while once.
        case preparing
        case installed
        case failed(String)
    }

    private(set) var phase: Phase
    /// Where the pinned revision's files live once installed.
    let directory: URL
    @ObservationIgnored private let root: URL
    @ObservationIgnored private var task: Task<Void, Never>?

    private static let log = Logger(subsystem: "io.github.joshdeanski.skyfall", category: "Parakeet")

    var isInstalled: Bool { phase == .installed }

    init(root: URL = StorageLayout().rootURL.appending(path: "Parakeet", directoryHint: .isDirectory)) {
        self.root = root
        directory = root.appending(path: ParakeetManifest.revision, directoryHint: .isDirectory)
        phase = Self.isComplete(directory) ? .installed : .absent
    }

    func download() {
        guard task == nil, !isInstalled else { return }
        phase = .downloading(fraction: 0)
        let root = root
        let directory = directory
        task = Task { [weak self] in
            do {
                try await Self.fetch(into: root, installing: directory) { fraction in
                    self?.phase = .downloading(fraction: fraction)
                }
                self?.phase = .preparing
                _ = try await ParakeetTranscriber.load(from: directory)
                self?.phase = .installed
            } catch {
                if Task.isCancelled {
                    self?.phase = Self.isComplete(directory) ? .installed : .absent
                } else {
                    Self.log.error("Parakeet install failed: \(error)")
                    self?.phase = .failed(
                        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            self?.task = nil
        }
    }

    func cancelDownload() {
        task?.cancel()
    }

    func remove() {
        task?.cancel()
        task = nil
        do {
            try FileManager.default.removeItem(at: root)
            phase = .absent
        } catch {
            Self.log.error("Parakeet removal failed: \(error)")
            phase = .failed("The model could not be removed.")
        }
    }

    /// Cacheless, never `URLSession.shared`, so the installed files stay the only copy on disk.
    nonisolated private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    /// Downloads into a staging folder that survives a relaunch, then moves it into place whole.
    nonisolated private static func fetch(
        into root: URL, installing directory: URL,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        let manager = FileManager.default
        let staging = root.appending(path: "partial-\(ParakeetManifest.revision)", directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        let total = Double(ParakeetManifest.totalBytes)
        var completed: Int64 = 0
        for file in ParakeetManifest.files {
            try Task.checkCancellation()
            let destination = staging.appending(path: file.path)
            // Only a verified file is ever moved into staging, so its size is proof enough.
            if size(of: destination) != file.size {
                try await download(file, to: destination, progress: progress, alreadyDone: completed)
            }
            completed += file.size
            await progress(Double(completed) / total)
        }
        if manager.fileExists(atPath: directory.path(percentEncoded: false)) {
            try manager.removeItem(at: directory)
        }
        try manager.moveItem(at: staging, to: directory)
        let entries = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries where entry.lastPathComponent != directory.lastPathComponent {
            try? manager.removeItem(at: entry)
        }
    }

    nonisolated private static func download(
        _ file: ParakeetManifest.File, to destination: URL,
        progress: @escaping @MainActor (Double) -> Void, alreadyDone: Int64
    ) async throws {
        guard let url = ParakeetManifest.url(for: file) else { throw ParakeetDownloadError.damaged }
        let total = Double(ParakeetManifest.totalBytes)
        let tracker = DownloadTracker()
        let reporter = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                await progress(Double(alreadyDone + tracker.received) / total)
            }
        }
        defer { reporter.cancel() }
        let (temporary, response) = try await session.download(from: url, delegate: tracker)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw ParakeetDownloadError.server(status) }
        try verify(temporary, matches: file)
        let manager = FileManager.default
        try manager.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: destination.path(percentEncoded: false)) {
            try manager.removeItem(at: destination)
        }
        try manager.moveItem(at: temporary, to: destination)
    }

    nonisolated private static func verify(_ url: URL, matches file: ParakeetManifest.File) throws {
        guard size(of: url) == file.size else { throw ParakeetDownloadError.damaged }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == file.sha256 else { throw ParakeetDownloadError.damaged }
    }

    nonisolated private static func isComplete(_ directory: URL) -> Bool {
        ParakeetManifest.files.allSatisfy { size(of: directory.appending(path: $0.path)) == $0.size }
    }

    nonisolated private static func size(of url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        return (attributes?[.size] as? NSNumber)?.int64Value
    }
}

/// Holds the task URLSession creates, so its byte count can be read while the download runs.
private final class DownloadTracker: NSObject, URLSessionTaskDelegate, Sendable {
    private let task = Mutex<URLSessionTask?>(nil)

    var received: Int64 {
        task.withLock { $0?.countOfBytesReceived ?? 0 }
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        self.task.withLock { $0 = task }
    }
}
