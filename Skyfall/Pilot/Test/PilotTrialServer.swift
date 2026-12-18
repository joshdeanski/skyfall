import Foundation
import Network

/// Serves the practice pages to the browser on this Mac, and takes in what they say about
/// themselves. It only answers this Mac, and only exists during a test run.
final class PilotTrialServer: @unchecked Sendable {
    private let listener: NWListener
    private let folder: URL
    private let queue = DispatchQueue(label: "skyfall.practice")
    private let lock = NSLock()
    private var states: [String: (n: Int, state: [String: String])] = [:]

    init?(folder: URL) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        self.listener = listener
        self.folder = folder
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, so: Data())
        }
        listener.start(queue: queue)
    }

    /// The port, once it's ready.
    func port() async -> UInt16? {
        for _ in 0..<100 {
            if case .ready = listener.state { return listener.port?.rawValue }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    func stop() { listener.cancel() }

    /// What the page that was opened for `run` last said. Empty until it has loaded.
    func state(of run: String) -> [String: String] { lock.withLock { states[run]?.state ?? [:] } }

    private func read(_ connection: NWConnection, so far: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, ended, error in
            guard let self else { return }
            let all = far + (data ?? Data())
            if let answer = self.answer(to: all) {
                connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
            } else if ended || error != nil || all.count > 1 << 21 {
                connection.cancel()
            } else {
                self.read(connection, so: all)
            }
        }
    }

    /// nil until the whole request is in.
    func answer(to request: Data) -> Data? {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: request[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = head[0].split(separator: " ").map(String.init)
        guard first.count >= 2 else { return Self.response(400, "text/plain", Data()) }
        let path = first[1].split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        if first[0] == "POST" {
            let length = head.dropFirst().first { $0.lowercased().hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            let body = request[end.upperBound...]
            guard body.count >= length else { return nil }
            struct Report: Decodable { var run: String, n: Int, state: [String: String] }
            if path == "/state", let report = try? JSONDecoder().decode(Report.self, from: body.prefix(length)) {
                // They can arrive out of order.
                lock.withLock { if report.n > states[report.run]?.n ?? 0 { states[report.run] = (report.n, report.state) } }
            }
            return Self.response(204, "text/plain", Data())
        }
        var name = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if name.isEmpty { name = "start" }
        if !name.contains(".") { name += ".html" }
        guard !name.contains("/"), let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return Self.response(404, "text/plain", Data("Not here".utf8)) }
        let type = name.hasSuffix(".css") ? "text/css" : name.hasSuffix(".js") ? "text/javascript" : "text/html; charset=utf-8"
        return Self.response(200, type, data)
    }

    private static func response(_ code: Int, _ type: String, _ body: Data) -> Data {
        Data("HTTP/1.1 \(code) \(code == 200 ? "OK" : code == 204 ? "No Content" : "Error")\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8) + body
    }
}
