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

final class SkyfallUpdaterTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("updater \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A stand-in app: a bundle with an Info.plist and a file to tell it by, not signed.
    private func makeApp(_ name: String, id: String = "io.github.joshdeanski.skyfall", version: String = "9.9.9", mark: String) throws -> URL {
        let app = folder.appendingPathComponent(name)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleExecutable": "Skyfall", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        try mark.write(to: contents.appendingPathComponent("mark.txt"), atomically: true, encoding: .utf8)
        return app
    }

    private func mark(_ app: URL) -> String? {
        try? String(contentsOf: app.appendingPathComponent("Contents/mark.txt"), encoding: .utf8)
    }

    func testTheNewCopyTakesTheOldOnesPlaceAndNothingIsLeftOver() throws {
        let app = try makeApp("Skyfall.app", mark: "old")
        let staged = try makeApp(".Skyfall-update-1.app", mark: "new")
        try SkyfallUpdater.install(staged, over: app)
        XCTAssertEqual(mark(app), "new")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Skyfall.app"])
    }

    func testTheOldCopyStaysWhenTheNewOneIsMissing() throws {
        let app = try makeApp("Skyfall.app", mark: "old")
        XCTAssertThrowsError(try SkyfallUpdater.install(folder.appendingPathComponent("gone.app"), over: app))
        XCTAssertEqual(mark(app), "old")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Skyfall.app"])
    }

    func testOnlySkyfallNewerAndSignedByItsDeveloperIsTaken() throws {
        let expected = SkyfallUpdater.Expected(bundleID: "io.github.joshdeanski.skyfall", team: "C3WW745472", newerThan: "0.2.1")
        XCTAssertThrowsError(try SkyfallUpdater.check(try makeApp("Other.app", id: "com.example.other", mark: ""), expected: expected)) {
            XCTAssertEqual($0 as? SkyfallUpdater.Failure, .notSkyfall("com.example.other"))
        }
        XCTAssertThrowsError(try SkyfallUpdater.check(try makeApp("Old.app", version: "0.2.1", mark: ""), expected: expected)) {
            XCTAssertEqual($0 as? SkyfallUpdater.Failure, .notNewer("0.2.1"))
        }
        XCTAssertThrowsError(try SkyfallUpdater.check(try makeApp("Unsigned.app", mark: ""), expected: expected)) {
            guard case .notTrusted? = $0 as? SkyfallUpdater.Failure else { return XCTFail("\($0)") }
        }
        // Signed and notarized, but by Apple, not Skyfall's developer.
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let id = try XCTUnwrap(Bundle(url: calculator)?.bundleIdentifier)
        XCTAssertThrowsError(try SkyfallUpdater.check(calculator, expected: .init(bundleID: id, team: "C3WW745472", newerThan: "0"))) {
            guard case .notTrusted? = $0 as? SkyfallUpdater.Failure else { return XCTFail("\($0)") }
        }
    }

    func testAnUnsignedAppInADiskImageIsRefusedAndTheDiskImageClosed() throws {
        let source = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: try makeApp("Skyfall.app", mark: "new"), to: source.appendingPathComponent("Skyfall.app"))
        let dmg = folder.appendingPathComponent("Skyfall.dmg")
        _ = try SkyfallUpdater.run("/usr/bin/hdiutil", ["create", "-volname", "Skyfall", "-srcfolder", source.path, "-format", "UDZO", "-fs", "APFS", dmg.path])
        let work = folder.appendingPathComponent("work")
        let staging = folder.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let expected = SkyfallUpdater.Expected(bundleID: "io.github.joshdeanski.skyfall", team: "C3WW745472", newerThan: "0.2.1")
        XCTAssertThrowsError(try SkyfallUpdater.prepare(dmg, in: work, stagingIn: staging, expected: expected)) {
            guard case .notTrusted? = $0 as? SkyfallUpdater.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [], "the refused copy is gone")
        let mounted = String(decoding: try SkyfallUpdater.run("/sbin/mount", []), as: UTF8.self)
        XCTAssertFalse(mounted.contains(work.path), "the disk image is closed")
    }

    /// On request, with a real release's disk image: SKYFALL_UPDATE_DMG=<path>.
    func testARealReleaseIsTaken() throws {
        guard let path = ProcessInfo.processInfo.environment["SKYFALL_UPDATE_DMG"] else { throw XCTSkip("only on request") }
        let expected = SkyfallUpdater.Expected(bundleID: "io.github.joshdeanski.skyfall", team: "C3WW745472", newerThan: "0.0.1")
        let staged = try SkyfallUpdater.prepare(URL(fileURLWithPath: path), in: folder.appendingPathComponent("work"), stagingIn: folder, expected: expected)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.appendingPathComponent("Contents/MacOS/Skyfall").path))
    }

    /// On request: SKYFALL_UPDATE_LIVE=1 downloads the latest release from GitHub and installs it over
    /// a stand-in copy, the whole way an update goes but reopening.
    func testTheLatestReleaseIsDownloadedCheckedAndPutInPlace() async throws {
        guard ProcessInfo.processInfo.environment["SKYFALL_UPDATE_LIVE"] != nil else { throw XCTSkip("only on request") }
        let release = try await SkyfallUpdates.fetchLatest()
        let download = try XCTUnwrap(release.download)
        let work = folder.appendingPathComponent("work")
        final class Seen: @unchecked Sendable { var progress: [Double] = [] }
        let seen = Seen()
        let dmg = try await SkyfallDownload.file(from: download, into: work) { seen.progress.append($0) }
        XCTAssertEqual(seen.progress.last ?? 0, 1, accuracy: 0.001)
        let app = try makeApp("Skyfall.app", version: "0.0.1", mark: "old")
        let expected = SkyfallUpdater.Expected(bundleID: "io.github.joshdeanski.skyfall", team: "C3WW745472", newerThan: "0.0.1")
        let staged = try SkyfallUpdater.prepare(dmg, in: work, stagingIn: folder, expected: expected)
        try SkyfallUpdater.install(staged, over: app)
        XCTAssertEqual(Bundle(url: app)?.infoDictionary?["CFBundleShortVersionString"] as? String, release.version)
        XCTAssertNil(mark(app))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["Skyfall.app", "work"])
    }

    func testReadsWhereTheDiskImageOpened() throws {
        let plist: [String: Any] = ["system-entities": [["dev-entry": "/dev/disk9"], ["dev-entry": "/dev/disk9s1", "mount-point": "/private/tmp/x/mount"]]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertEqual(SkyfallUpdater.mountPoints(fromAttach: data), ["/private/tmp/x/mount"])
        XCTAssertEqual(SkyfallUpdater.mountPoints(fromAttach: Data("nope".utf8)), [])
    }

    func testQuotesPathsForTheShellAndAppleScript() {
        XCTAssertEqual(SkyfallUpdater.shellQuoted("/Applications/Joe's Apps/Skyfall.app"), #"'/Applications/Joe'\''s Apps/Skyfall.app'"#)
        XCTAssertEqual(SkyfallUpdater.appleScriptQuoted(#"say "hi" \ there"#), #"say \"hi\" \\ there"#)
    }

    @MainActor
    func testACopyThatCantBeReplacedWhereItIsIsSaidSo() {
        XCTAssertNotNil(SkyfallUpdater.whyNotInPlace(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Skyfall.app")))
        XCTAssertNil(SkyfallUpdater.whyNotInPlace(folder.appendingPathComponent("Skyfall.app")))
    }
}
