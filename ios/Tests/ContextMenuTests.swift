import UIKit
import XCTest

/// A row's or a workspace's menu as the page sends it, and the sheet the app
/// shows for it (ContextMenu); holding a row on a device is the walkthrough's.
final class ContextMenuTests: XCTestCase {
    private let sent = Data("""
    {"title":"Rill","held":true,"items":[{"title":"Move in reporting tree…","destructive":false},
    {"title":"Archive","destructive":true}],"metadata":{"url":"https://lanyard.example.org/"}}
    """.utf8)

    @MainActor
    func testTheMenuIsTheItemsThePageSentInItsOrderThenCancel() throws {
        let menu = try JSONDecoder().decode(ContextMenu.self, from: sent)
        XCTAssertEqual(menu.title, "Rill")
        XCTAssertTrue(menu.held)

        let sheet = menu.sheet { _ in }
        XCTAssertEqual(sheet.preferredStyle, .actionSheet)
        XCTAssertEqual(sheet.title, "Rill")
        XCTAssertEqual(sheet.actions.map(\.title), ["Move in reporting tree…", "Archive", "Cancel"])
        XCTAssertEqual(sheet.actions.map(\.style), [.default, .destructive, .cancel])
    }

    func testTheAnswerNamesTheItemByItsPlace() throws {
        let answer = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ContextMenu.Choice(index: 1))) as? [String: Int]
        XCTAssertEqual(answer, ["index": 1])
    }

    func testAMenuFromTheButtonIsNotAHold() throws {
        let tapped = Data(#"{"title":"Home","held":false,"items":[{"title":"Connectors","destructive":false}]}"#.utf8)
        let menu = try JSONDecoder().decode(ContextMenu.self, from: tapped)
        XCTAssertFalse(menu.held)
        XCTAssertEqual(menu.items, [ContextMenu.Item(title: "Connectors", destructive: false)])
    }
}
