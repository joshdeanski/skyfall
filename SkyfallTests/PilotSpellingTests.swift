import XCTest
@testable import Skyfall

@MainActor
final class PilotSpellingTests: XCTestCase {
    func testTheUsersOwnEnglish() {
        XCTAssertEqual(PilotSpelling.local("So the color should be dark blue.", language: "en_AU"), "So the colour should be dark blue.")
        XCTAssertEqual(PilotSpelling.local("Center it, then organize the rest.", language: "en_AU"), "Centre it, then organise the rest.")
        for same in ["So the color should be dark blue.", "Center it."] { XCTAssertEqual(PilotSpelling.local(same, language: "en_US"), same) }
        for same in ["Meet Priya at the Zentrel office on Wednesday.", "The gate is broken.", "Check the meter.", "We met at Rockefeller Center."] { XCTAssertEqual(PilotSpelling.local(same, language: "en_AU"), same) }
        XCTAssertEqual(PilotSpelling.local("Die color ist schwarz.", language: "de_DE"), "Die color ist schwarz.")
    }
}
