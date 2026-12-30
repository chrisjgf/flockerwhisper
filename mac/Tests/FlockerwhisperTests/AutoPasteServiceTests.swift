import FlockerwhisperCore
import XCTest

@MainActor
final class AutoPasteServiceTests: XCTestCase {
    func testPasteSucceedsWhenAccessibilityTrusted() async {
        var postCount = 0
        let service = AutoPasteService(
            checkAccessibilityTrust: { true },
            promptAccessibilityTrust: {
                XCTFail("Should not prompt when already trusted")
                return true
            },
            postPasteShortcut: {
                postCount += 1
                return true
            }
        )

        let result = await service.paste(promptIfUntrusted: true, settleDelay: .zero)
        XCTAssertEqual(result, .pasted)
        XCTAssertEqual(postCount, 1)
    }

    func testPastePromptsOnceWhenUntrustedAndReturnsPermissionRequired() async {
        var promptCount = 0
        var postCount = 0
        let service = AutoPasteService(
            checkAccessibilityTrust: { false },
            promptAccessibilityTrust: {
                promptCount += 1
                return false
            },
            postPasteShortcut: {
                postCount += 1
                return true
            }
        )

        let first = await service.paste(promptIfUntrusted: true, settleDelay: .zero)
        let second = await service.paste(promptIfUntrusted: true, settleDelay: .zero)

        XCTAssertEqual(first, .permissionRequired)
        XCTAssertEqual(second, .permissionRequired)
        XCTAssertEqual(promptCount, 1)
        XCTAssertEqual(postCount, 0)
    }

    func testPasteRespectsPromptIfUntrustedFalse() async {
        var promptCount = 0
        let service = AutoPasteService(
            checkAccessibilityTrust: { false },
            promptAccessibilityTrust: {
                promptCount += 1
                return false
            },
            postPasteShortcut: { true }
        )

        let result = await service.paste(promptIfUntrusted: false, settleDelay: .zero)
        XCTAssertEqual(result, .permissionRequired)
        XCTAssertEqual(promptCount, 0)
    }

    func testPasteReturnsFailedWhenEventPostFails() async {
        let service = AutoPasteService(
            checkAccessibilityTrust: { true },
            promptAccessibilityTrust: { true },
            postPasteShortcut: { false }
        )

        let result = await service.paste(promptIfUntrusted: true, settleDelay: .zero)
        XCTAssertEqual(result, .failed)
    }
}
