import UIKit

/// What a page sends the app's context-menu component: an agent's row menu
/// or a workspace's menu (conversations/_row_menu, _group; web side
/// app/javascript/native/context_menu_controller.js), its items in the page's
/// order and words, and whether a hold opened it.
struct ContextMenu: Decodable, Equatable {
    let title: String?
    let items: [Item]
    let held: Bool

    struct Item: Decodable, Equatable {
        let title: String
        let destructive: Bool

        var style: UIAlertAction.Style { destructive ? .destructive : .default }
    }

    /// The page's answer: the item chosen, by its place in the sheet.
    struct Choice: Encodable, Equatable {
        let index: Int
    }

    /// The sheet iOS's own lists show: the items, then Cancel on its own.
    /// `choose` hears the place of the item tapped; Cancel tells the page nothing.
    @MainActor
    func sheet(choose: @escaping @MainActor (Int) -> Void) -> UIAlertController {
        let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
        for (index, item) in items.enumerated() {
            sheet.addAction(UIAlertAction(title: item.title, style: item.style) { _ in choose(index) })
        }
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sheet.view.accessibilityIdentifier = "context-menu"
        return sheet
    }
}
