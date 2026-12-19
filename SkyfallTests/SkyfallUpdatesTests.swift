import XCTest
@testable import Skyfall

@MainActor
final class SkyfallUpdatesTests: XCTestCase {
    func testComparesVersionsNumberByNumber() {
        XCTAssertTrue(SkyfallUpdates.isNewer("0.2.0", than: "0.1.0"))
        XCTAssertTrue(SkyfallUpdates.isNewer("0.10.0", than: "0.9.1"))
        XCTAssertTrue(SkyfallUpdates.isNewer("1.0", than: "0.9.9"))
        XCTAssertFalse(SkyfallUpdates.isNewer("0.1.0", than: "0.1.0"))
        XCTAssertFalse(SkyfallUpdates.isNewer("0.1", than: "0.1.0"))
        XCTAssertFalse(SkyfallUpdates.isNewer("0.1.0", than: "0.2.0"))
        XCTAssertEqual(SkyfallUpdates.version(from: "v1.2.3"), "1.2.3")
    }

    func testReadsTheLatestRelease() {
        let json = #"{"tag_name": "v0.3.0", "html_url": "https://github.com/joshdeanski/skyfall/releases/tag/v0.3.0", "assets": [{"name": "Skyfall.zip", "browser_download_url": "https://example.com/Skyfall.zip"}, {"name": "Skyfall-0.3.0.dmg", "browser_download_url": "https://example.com/Skyfall-0.3.0.dmg"}]}"#
        let release = SkyfallUpdates.parse(Data(json.utf8))
        XCTAssertEqual(release?.version, "0.3.0")
        XCTAssertEqual(release?.download?.absoluteString, "https://example.com/Skyfall-0.3.0.dmg")
        XCTAssertEqual(release?.page.absoluteString, "https://github.com/joshdeanski/skyfall/releases/tag/v0.3.0")
        XCTAssertNil(SkyfallUpdates.parse(Data("{}".utf8)))
    }
}
