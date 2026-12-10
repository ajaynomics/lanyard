import Foundation
import LocalAuthentication

/// Allow on a waiting card asks for the phone's owner first: Face ID, Touch ID
/// or the passcode (#602). Someone else holding an unlocked phone can't allow
/// what an agent asked. Deny never asks: refusing is always safe. Nothing on
/// the server changes; the page still answers as the web's does.
@MainActor
struct AllowGate {
    /// Asks the phone's owner, and says whether they passed. A test stands in
    /// (AllowGateTests); Face ID itself only shows on a device.
    var authenticate: @MainActor (String) async -> Bool = { await AllowGate.deviceOwner($0) }

    /// Sends the choice, once the owner confirms an Allow. False when nothing
    /// was sent, so the buttons are offered again.
    @discardableResult
    func choose(_ choice: String, send: (String) -> Void) async -> Bool {
        if choice == "allow" {
            guard await authenticate("Allow what your agent asked.") else { return false }
        }
        send(choice)
        return true
    }

    /// Face ID or Touch ID, falling back to the passcode. A phone with no
    /// passcode can't confirm its owner, so Allow there is refused; Deny
    /// still works, and the card can be allowed in a browser.
    nonisolated static func deviceOwner(_ reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return false }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}
