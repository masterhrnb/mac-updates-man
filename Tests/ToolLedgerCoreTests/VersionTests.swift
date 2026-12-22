import XCTest
@testable import ToolLedgerCore

final class VersionTests: XCTestCase {
    func testOrder() {
        // 左が古い、右が新しい
        for (old, new) in [("1.2", "1.10"), ("1.0b2", "1.0"), ("1.0.0-beta.2", "1.0.0"), ("1.0.0-beta.2", "1.0.0-beta.10"),
                           ("1.0rc1", "1.0"), ("1.0", "1.0.post1"), ("1.1.1", "1.1.1w"), ("1.1.1a", "1.1.1b"),
                           ("1.2.3", "1.2.3_1"), ("v1.9", "2.0"), ("2024.12.1", "2025.1.0"), ("1.0.0-alpha", "1.0.0-beta"),
                           ("99999999999999999999", "100000000000000000000")] {
            XCTAssertTrue(Version.isNewer(new, than: old), "\(old) < \(new)")
            XCTAssertFalse(Version.isNewer(old, than: new), "\(new) > \(old)")
        }
    }

    func testSame() {
        for (a, b) in [("1.0", "1.0.0"), ("v2.3", "2.3"), ("1.2.3+45", "1.2.3"), ("7.0.5 (12345)", "7.0.5"), ("1.02", "1.2")] {
            XCTAssertEqual(Version.compare(a, b), .orderedSame, "\(a) = \(b)")
        }
    }

    func testTag() {
        XCTAssertEqual(Version.fromTag("v1.2.3"), "1.2.3")
        XCTAssertEqual(Version.fromTag("desktop-v2.0"), "2.0")
        XCTAssertEqual(Version.fromTag("app@1.4.0"), "1.4.0")
        XCTAssertEqual(Version.fromTag("k9s-v0.32"), "0.32")
        XCTAssertNil(Version.fromTag("stable"))
    }

    func testCask() {
        XCTAssertEqual(Version.caskState(cask: "1.3.0,456", short: "1.2.0", build: "400"), .available)
        XCTAssertEqual(Version.caskState(cask: "1.3.0,456", short: "1.3", build: "456"), .current)
        XCTAssertEqual(Version.caskState(cask: "5.4.12033", short: "5.4", build: "12033"), .current)
        XCTAssertEqual(Version.caskState(cask: "1.2.0", short: "1.3.0", build: "1"), .current)
        XCTAssertNil(Version.caskState(cask: "latest", short: "1.0", build: "1"))
        XCTAssertNil(Version.caskState(cask: "2024.1", short: "24.1", build: nil), "番号の付け方が違うものは比べない")
        XCTAssertNil(Version.caskState(cask: "1.0", short: nil, build: nil))
    }
}
