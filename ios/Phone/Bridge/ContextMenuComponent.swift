import HotwireNative
import UIKit

/// An agent's row menu or a workspace's menu as an iOS action sheet, opened
/// by holding the row or by its ⋯ button (ContextMenu). A tap replies with
/// the item's place, and the page presses its own, so each does what the
/// web's menu does. Bridge Components' menu is the bar's, one a page; these
/// are one a row, so the component is the app's (web side:
/// app/javascript/native/context_menu_controller.js).
final class ContextMenuComponent: BridgeComponent {
    override nonisolated class var name: String { "context-menu" }

    private var viewController: UIViewController? { delegate?.destination as? UIViewController }

    override func onReceive(message: Message) {
        // One sheet at a time: a second hold while one shows is ignored.
        guard message.event == "show", let menu: ContextMenu = message.data(), let viewController,
              viewController.presentedViewController == nil else { return }
        let sheet = menu.sheet { [weak self] index in self?.choose(index) }
        // A hold is felt, as iOS's own long press is; a tap on ⋯ is not.
        if menu.held { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        viewController.present(sheet, animated: true)
    }

    private func choose(_ index: Int) {
        reply(to: "show", with: ContextMenu.Choice(index: index))
    }
}
