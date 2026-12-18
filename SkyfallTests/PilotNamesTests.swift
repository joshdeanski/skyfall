import XCTest
@testable import Skyfall

@MainActor
final class PilotNamesTests: XCTestCase {
    func testNamesArePickedUpFromTitles() throws {
        let suite = "pilot-names-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); PilotNames.forgetForTest() }
        PilotNames.forgetForTest()
        PilotNames.learn(from: ["Welcome to Zyntrel - Dashboard"], defaults)
        XCTAssertEqual(PilotNames.known(defaults), [], "seen once could be anything")
        PilotNames.learn(from: ["Welcome to Zyntrel - Dashboard"], defaults)
        XCTAssertEqual(PilotNames.known(defaults), [], "the same window, still open")
        PilotNames.learn(from: ["Inbox (3) - sam@zyntrel.com - zyntrel Mail"], defaults)
        XCTAssertEqual(PilotNames.known(defaults), ["Zyntrel"])
    }

    func testOrdinaryWordsAndCodesAreNot() {
        XCTAssertEqual(PilotNames.unusual(in: "What's new at Zyntrel: a tour o…dvanced plans"), ["Zyntrel"], "half a word isn't one")
        XCTAssertEqual(PilotNames.unusual(in: "The garden plans for Monday 2048 XKCD 16GB qwrtz"), [])
    }

    func testNamesAreWrittenAsTheyAre() {
        func corrected(_ said: String, _ names: [String] = ["Zentrel", "sam.reedly@example.com"]) -> [String?] { let it = PilotNames.corrected(said, names); return [it.text, it.other] }
        XCTAssertEqual(corrected("Go to the GetSentrel channel."), ["Go to the Get Zentrel channel.", nil], "no such word, so it can only be the name")
        XCTAssertEqual(corrected("Open the sentrel website."), ["Open the sentrel website.", "Open the Zentrel website."], "could be either")
        XCTAssertEqual(corrected("And CC Sam Reed ly@example.com."), ["And CC sam.reedly@example.com.", nil])
        XCTAssertEqual(corrected("Open the Zentrel website."), ["Open the Zentrel website.", nil])
        XCTAssertEqual(corrected("The central station is closed."), ["The central station is closed.", nil])
    }
}
