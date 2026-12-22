import Foundation

/// All the phone and the Watch say to each other, over WatchConnectivity's
/// sendMessage while the phone's app runs, else transferUserInfo: the Watch asks for a token, and the phone, signed in,
/// hands one over; signing out on the phone tells the Watch to forget its own.
/// Every request to Rails goes from the Watch itself
/// (docs/design.md, "The Watch, with its own token").
enum TokenHandoff: Equatable, Sendable {
    /// From the Watch: it has no token. Its name is for Settings to show.
    case ask(watchName: String)
    /// From the phone: the Watch's own token, made for it by Rails.
    case token(String)
    /// From the phone: the person signed out there (its Settings). Rails has
    /// revoked the Watch's token already; the Watch forgets it and asks again.
    /// When the phone sent it: a token the Watch got later is a newer one.
    /// None from an older phone: the Watch forgets whatever it holds.
    case signedOut(sentAt: Date?)

    var userInfo: [String: Any] {
        switch self {
        case .ask(let name): ["ask": name]
        case .token(let token): ["token": token]
        case .signedOut(let sentAt?): ["signedOut": true, "sentAt": sentAt.timeIntervalSince1970]
        case .signedOut(nil): ["signedOut": true]
        }
    }

    init?(_ userInfo: [String: Any]) {
        if let token = userInfo["token"] as? String, !token.isEmpty {
            self = .token(token)
        } else if let name = userInfo["ask"] as? String {
            self = .ask(watchName: name)
        } else if userInfo["signedOut"] as? Bool == true {
            self = .signedOut(sentAt: (userInfo["sentAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        } else {
            return nil
        }
    }

    /// Whether this sign-out reaches a token the Watch received at
    /// `receivedAt`. Not one received after the sign-out was sent: that
    /// token was made since, and forgetting it would mint yet another.
    func signsOut(tokenReceivedAt receivedAt: Date?) -> Bool {
        guard case .signedOut(let sentAt) = self else { return false }
        guard let sentAt, let receivedAt else { return true }
        return receivedAt <= sentAt
    }

    /// Which message, for the logs: never the token.
    var kind: String {
        switch self {
        case .ask: "ask"
        case .token: "token"
        case .signedOut: "signedOut"
        }
    }
}
