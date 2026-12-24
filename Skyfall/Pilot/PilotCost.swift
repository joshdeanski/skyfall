import Foundation

/// What one AI model has used in a session, and what that costs.
struct PilotSpend: Equatable, Sendable {
    var requests = 0
    var input = 0, written = 0, read = 0, output = 0
    /// In US dollars. nil when the model's price isn't known: better no figure than a wrong one.
    var dollars: Double? = 0

    mutating func add(_ usage: TokenUsage, model: String, on date: Date = Date()) {
        requests += 1
        input += usage.inputTokens
        written += usage.cacheWriteTokens ?? 0
        read += usage.cachedTokens ?? 0
        output += usage.outputTokens
        dollars = PilotPrice.of(model, prompt: usage.inputTokens + (usage.cacheWriteTokens ?? 0) + (usage.cachedTokens ?? 0), on: date)
            .flatMap { price in dollars.map { $0 + price.cost(usage) } }
    }
}

/// Public prices in US dollars per million tokens, as of December 2026. Cache writes are for the
/// five-minute cache, the one Pilot uses.
struct PilotPrice: Equatable, Sendable {
    var input: Double, written: Double, read: Double, output: Double

    func cost(_ usage: TokenUsage) -> Double {
        (Double(usage.inputTokens) * input + Double(usage.cacheWriteTokens ?? 0) * written
            + Double(usage.cachedTokens ?? 0) * read + Double(usage.outputTokens) * output) / 1_000_000
    }

    /// 1 January 2027, UTC, when Jev's introductory price ends.
    static let jevFullPriceFrom = Date(timeIntervalSince1970: 1_798_761_600)

    static func of(_ model: String, prompt: Int, on date: Date) -> PilotPrice? {
        switch model {
        case "claude-fable-5-2": .init(input: 8, written: 10, read: 0.20, output: 40)
        case "claude-opus-5-5", "claude-opus-5-6": .init(input: 4, written: 5, read: 0.20, output: 20)
        case "claude-sonnet-5-5", "claude-sonnet-5-6": .init(input: 2, written: 2.50, read: 0.10, output: 10)
        // Each request is priced by its own length.
        case "claude-haiku-5-5": prompt > 100_000 ? .init(input: 0.50, written: 0.625, read: 0.05, output: 2.50) : .init(input: 0.10, written: 0.125, read: 0.01, output: 0.50)
        case "jev-1.16.0": .init(input: date < jevFullPriceFrom ? 0.021 : 0.042, written: 0, read: 0, output: 0)
        default: nil
        }
    }
}

/// The table at the top of details.txt.
enum PilotSpendTable {
    static let width = 128
    static let lines = 10

    static func name(of model: String) -> String {
        let ai = model.hasPrefix("jev") ? "Jev" : model.contains("claude") ? "Claude" : "Other"
        return "\(ai) (\(model))"
    }

    static func text(_ spend: [String: PilotSpend]) -> String {
        func row(_ name: String, _ cells: [String]) -> String {
            String(name.prefix(34)).padding(toLength: 34, withPad: " ", startingAt: 0)
                + cells.map { String(repeating: " ", count: max(1, 13 - $0.count)) + $0 }.joined()
        }
        func cells(_ s: PilotSpend) -> [String] {
            [s.requests, s.input, s.written, s.read, s.output].map(number) + [s.dollars.map { String(format: "$%.4f", $0) } ?? "no price"]
        }
        let models = spend.sorted { ($0.value.dollars ?? 0, $1.key) > ($1.value.dollars ?? 0, $0.key) }
        var total = PilotSpend()
        for (_, s) in models {
            total.requests += s.requests; total.input += s.input; total.written += s.written; total.read += s.read; total.output += s.output
            total.dollars = (total.dollars ?? 0) + (s.dollars ?? 0)
        }
        let unpriced = models.contains { $0.value.dollars == nil }
        return (["TOKENS AND COST (estimated from public prices, US dollars)",
                 row("AI", ["Requests", "New in", "Cache write", "Cache read", "Out", "Est. cost"])]
            + models.prefix(lines - 5).map { row(name(of: $0.key), cells($0.value)) }
            + [row("Total", cells(total)) + (unpriced ? " + unpriced" : "")]).joined(separator: "\n")
    }

    private static func number(_ value: Int) -> String {
        value.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
    }
}
