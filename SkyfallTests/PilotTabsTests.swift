import XCTest
@testable import Skyfall

@MainActor
final class PilotTabsTests: XCTestCase {
    func testASiteIsKnownByTheNameInTheTitle() {
        for (host, title) in [("www.youtube.com", "how to build a shed - YouTube"), ("youtube.com", "YouTube"), ("www.jbhifi.com.au", "Search results: 'macbook air' | JB Hi-Fi"),
                              ("wikipedia.org", "Wikipedia, the free encyclopedia"), ("en.wikipedia.org", "Sydney Opera House - Wikipedia")] {
            XCTAssertEqual(PilotTabs.isOn(host, title), !host.hasPrefix("en."), "\(host) · \(title)")
        }
        XCTAssertFalse(PilotTabs.isOn("apple.com", "How to bake an apple pie - Food"))
        XCTAssertFalse(PilotTabs.isOn("youtube.com", "Why YouTube works | A blog"))
        XCTAssertFalse(PilotTabs.isOn("mail.example.com", "Mail"), "not the site's own name")
    }

    func testShortenedTitlesAreTheSame() {
        XCTAssertTrue(PilotTabs.isSame("What’s New in Paper: A Tour of Our Latest Features", "What’s New in Paper: A Tour o… Advanced - YouTube 🔊"))
        XCTAssertFalse(PilotTabs.isSame("Inbox (3)", "Drafts (3)"))
        XCTAssertFalse(PilotTabs.isSame("New Tab", ""))
    }

    func testOnlyTabsThatCameLaterAreClosed() {
        func tab(_ title: String) -> PilotTabs.Tab { .init(title: title, frame: .init(x: 0, y: 0, width: 10, height: 10)) }
        XCTAssertNil(PilotTrialStager.newest(of: [tab("Mine"), tab("Inbox (4)")], since: ["Mine", "Inbox (3)"]), "a title can change by itself")
        XCTAssertEqual(PilotTrialStager.newest(of: [tab("Mine"), tab("Game"), tab("Game")], since: ["Mine", "Game"])?.title, "Game")
        XCTAssertEqual(PilotTrialStager.newest(of: [tab("Mine"), tab("Advert"), tab("Other")], since: ["Mine", "Other"])?.title, "Advert")
        XCTAssertNil(PilotTrialStager.newest(of: [tab("Mine")], since: ["Mine", "Closed by hand"]))
    }

    func testMadeUpAddressesAreToldApart() {
        XCTAssertTrue(PilotController.isFrontPage(URL(string: "https://www.example.com/")!))
        XCTAssertFalse(PilotController.isFrontPage(URL(string: "https://example.com/results?q=shed")!))
        let rest = PilotController.rest(of: URL(string: "https://example.com/au/Prices/")!)
        XCTAssertEqual(rest, "/au/prices")
        XCTAssertTrue(PilotController.squeezed("go to example.com slash au slash prices").contains(rest))
        XCTAssertTrue(PilotController.squeezed("Open https://example.com/au/prices please").contains(rest))
        XCTAssertFalse(PilotController.squeezed("go to the prices page").contains(rest))
    }

    func testWindowMovesStayOnTheDisplay() {
        let usable = CGRect(x: 0, y: 30, width: 1000, height: 700), window = CGRect(x: 600, y: 100, width: 400, height: 400)
        for move in PilotWindowMove.allCases {
            let frame = move.frame(of: window, in: usable, little: false)
            XCTAssertTrue(usable.insetBy(dx: -0.01, dy: -0.01).contains(frame), move.rawValue)
        }
        XCTAssertEqual(PilotWindowMove.rightHalf.frame(of: window, in: usable, little: false), CGRect(x: 500, y: 30, width: 500, height: 700))
        XCTAssertEqual(PilotWindowMove.narrower.frame(of: window, in: usable, little: true), CGRect(x: 600, y: 100, width: 340, height: 400))
        XCTAssertEqual(PilotWindowMove.wider.frame(of: window, in: usable, little: false), CGRect(x: 500, y: 100, width: 500, height: 400), "moved rather than cut off")
        XCTAssertEqual(PilotWindowMove.centre.frame(of: window, in: usable, little: false), CGRect(x: 300, y: 180, width: 400, height: 400))
        XCTAssertEqual(Set((PilotJev.windowMove["criteria"] as! [String: String]).keys).subtracting(["other"]), Set(PilotWindowMove.allCases.map(\.rawValue)))
    }
}
