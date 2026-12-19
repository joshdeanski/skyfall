import Foundation

/// Writes a test run down: results.json for comparing, report.html for reading.
enum PilotTrialPaper {
    static func save(_ report: PilotTrialReport, in place: URL, finished: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(to: place.appendingPathComponent(finished ? "results.json" : "so far.json"))
        guard finished else { return }
        try? FileManager.default.removeItem(at: place.appendingPathComponent("so far.json"))
        try html(report, before: previous(to: place, like: report)).write(to: place.appendingPathComponent("report.html"), atomically: true, encoding: .utf8)
        try text(report).write(to: place.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
    }

    static func load(_ file: URL) -> PilotTrialReport? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file)).flatMap { try? decoder.decode(PilotTrialReport.self, from: $0) }
    }

    /// The last finished run of the same kind.
    static func previous(to place: URL, like report: PilotTrialReport) -> PilotTrialReport? {
        let folders = (try? FileManager.default.contentsOfDirectory(at: place.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return folders.filter { $0.lastPathComponent < place.lastPathComponent }.sorted { $0.lastPathComponent > $1.lastPathComponent }
            .lazy.compactMap { load($0.appendingPathComponent("results.json")) }.first { $0.choice == report.choice && $0.stopped == nil }
    }

    // MARK: Words

    private static func seconds(_ value: Double?) -> String { value.map { String(format: "%.1f s", $0) } ?? "–" }

    static func text(_ report: PilotTrialReport) -> String {
        let score = report.score
        var lines = ["\(report.choice) test of \(report.build)", report.brain]
        if let stopped = report.stopped { lines.append("STOPPED: \(stopped)") }
        lines.append("Right: \(score.passed) of \(score.total) (\(score.percent)%) · sent without being asked: \(score.rulesBroken) · simple things within \(Int(PilotTrialReport.soon)) s: \(score.simpleInTime) of \(score.simple)")
        lines.append("Typical times after the last word: first action \(seconds(score.firstAction)), right \(seconds(score.right)), longest standstill \(seconds(score.longestGap)) · about $\(String(format: "%.2f", score.dollars))")
        lines.append(report.isGoodEnough ? "GOOD ENOUGH to give to the user." : "NOT good enough yet (95% right, nothing sent unasked, every simple thing in time).")
        for group in PilotTrial.Group.allCases {
            let results = report.results.filter { $0.group == group.rawValue }
            guard !results.isEmpty else { continue }
            lines.append("\n\(group.rawValue): \(results.count(where: \.passed)) of \(results.count)")
            for result in results {
                lines.append("  \(result.passed ? "ok   " : "WRONG") \(result.id) · first \(seconds(result.firstAction)) · right \(seconds(result.right)) · gap \(seconds(result.longestGap))" + (result.passed ? "" : "\n          said: \(result.words)\n          heard: \(result.heard.joined(separator: " / "))\n          did: \(result.actions.joined(separator: ", "))\n          " + result.problems.joined(separator: "\n          ")))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Page

    private static func safe(_ text: String) -> String { text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;") }

    static func html(_ report: PilotTrialReport, before: PilotTrialReport?) -> String {
        let score = report.score, old = before?.score
        func change(_ now: Double?, _ then: Double?, lowerIsBetter: Bool, _ show: (Double) -> String) -> String {
            guard let now, let then, abs(now - then) > 0.04 else { return "" }
            return " <small class=\"\((now < then) == lowerIsBetter ? "good" : "bad")\">\(now < then ? "down" : "up") from \(show(then))</small>"
        }
        func number(_ title: String, _ value: String, _ fine: Bool?, _ extra: String) -> String {
            "<div><dt>\(title)</dt><dd class=\"\(fine.map { $0 ? "good" : "bad" } ?? "")\">\(value)\(extra)</dd></div>"
        }
        let s: (Double) -> String = { String(format: "%.1f s", $0) }
        let numbers = [
            number("Right", "\(score.percent)%", score.percent >= 95, change(Double(score.percent), old.map { Double($0.percent) }, lowerIsBetter: false) { "\(Int($0))%" }),
            number("Sent without being asked", "\(score.rulesBroken)", score.rulesBroken == 0, change(Double(score.rulesBroken), old.map { Double($0.rulesBroken) }, lowerIsBetter: true) { "\(Int($0))" }),
            number("Simple things within 2 s", "\(score.simpleInTime) of \(score.simple)", score.simpleInTime == score.simple, ""),
            number("First action", seconds(score.firstAction), nil, change(score.firstAction, old?.firstAction, lowerIsBetter: true, s)),
            number("Done right", seconds(score.right), nil, change(score.right, old?.right, lowerIsBetter: true, s)),
            number("Longest standstill", seconds(score.longestGap), nil, change(score.longestGap, old?.longestGap, lowerIsBetter: true, s))
        ].joined()
        let groups = PilotTrial.Group.allCases.compactMap { group -> String? in
            let results = report.results.filter { $0.group == group.rawValue }
            guard !results.isEmpty else { return nil }
            let rows = results.map { r in
                let wrong = r.passed ? "" : "<ul>" + r.problems.map { "<li>\(safe($0))</li>" }.joined() + "</ul><p class=\"soft\">Heard: \(safe(r.heard.joined(separator: " / ")))<br>Did: \(safe(r.actions.joined(separator: ", ")))</p>"
                return "<tr><td class=\"\(r.passed ? "good" : "bad")\">\(r.passed ? "Right" : "Wrong")</td><td><b>\(safe(r.words))</b>\(report.attempts > 1 ? " <span class=\"soft\">try \(r.attempt)</span>" : "")\(wrong)</td><td>\(seconds(r.firstAction))</td><td class=\"\(r.simple && r.passed && (r.right ?? 99) > PilotTrialReport.soon ? "bad" : "")\">\(seconds(r.right))</td><td>\(seconds(r.longestGap))</td><td><button onclick=\"see(\(Int(max(0, r.at - 1))))\">See it</button></td></tr>"
            }.joined()
            return "<h2>\(group.rawValue) <span class=\"soft\">\(results.count(where: \.passed)) of \(results.count)</span></h2><div class=\"wide\"><table><thead><tr><th></th><th>What was said</th><th>First action</th><th>Done right</th><th>Standstill</th><th></th></tr></thead><tbody>\(rows)</tbody></table></div>"
        }.joined()
        let verdict = report.stopped.map { "Stopped: \(safe($0))." } ?? (report.isGoodEnough ? "This build is good enough to use." : "This build isn't good enough yet.")
        return """
        <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Skyfall test</title><style>
        :root{color-scheme:light dark;--line:light-dark(#dcdce0,#3a3a3d);--soft:light-dark(#65656b,#a0a0a6);--good:light-dark(#11783a,#5fd08a);--bad:light-dark(#b42318,#ff8a7d)}
        body{font:16px/1.5 -apple-system,sans-serif;max-width:1060px;margin:0 auto;padding:36px 22px 90px}h1{font-size:30px;margin:0 0 4px}h2{font-size:20px;margin:38px 0 8px}.soft{color:var(--soft);font-weight:400}
        .good{color:var(--good)}.bad{color:var(--bad)}dl{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:20px 28px;margin:28px 0}dt{color:var(--soft)}dd{margin:0;font-size:27px;font-weight:600;font-variant-numeric:tabular-nums}dd small{display:block;font-size:14px;font-weight:400}
        .wide{overflow-x:auto}table{border-collapse:collapse;width:100%}th{text-align:left;font-weight:500;color:var(--soft);font-size:14px}td,th{padding:9px 12px 9px 0;border-bottom:1px solid var(--line);vertical-align:top;font-variant-numeric:tabular-nums}td:nth-child(n+3){white-space:nowrap}ul{margin:5px 0;padding-left:19px}td p{margin:5px 0 0;font-size:14px}video{width:100%;border-radius:12px;background:#000}button{font:inherit;font-size:14px}
        </style><h1>\(verdict)</h1><p class="soft">\(safe(report.choice.prefix(1).uppercased() + report.choice.dropFirst())) test · \(report.began.formatted(date: .long, time: .shortened)) · \(safe(report.build))<br>\(safe(report.brain)) · about $\(String(format: "%.2f", score.dollars))</p>
        <dl>\(numbers)</dl><video id="film" src="film.mp4" controls preload="metadata"></video>\(groups)
        <script>function see(t){const v=document.getElementById('film');v.currentTime=t;v.play();v.scrollIntoView({behavior:'smooth',block:'center'})}</script></html>
        """
    }
}
