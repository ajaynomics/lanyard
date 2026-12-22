import Foundation
import os
import WatchConnectivity
import WatchKit

/// What the Watch's link to the phone did, for `log show` (BUILD.md). Steps,
/// states and status codes only: never the token.
private let log = Logger(subsystem: "org.durableassistants", category: "watch-link")

/// The Watch's link to the phone, for one thing only: getting the Watch's own
/// token (TokenHandoff). Every request goes to Rails directly (Rails).
@MainActor
final class PhoneLink: NSObject, ObservableObject {
    static let shared = PhoneLink()

    private let store = TokenStore(base: baseURL)

    /// The token Rails made for this Watch. None: the Watch has asked the
    /// phone for one, which it gets when the phone's app next runs.
    @Published private(set) var token: String?
    /// When this run received its token: a sign-out the phone sent before
    /// then is about an older one (TokenHandoff.signsOut).
    private var receivedAt: Date?

    func start() {
        token = store.read()
        log.notice("start token=\(self.token == nil ? "none" : "kept", privacy: .public)")
        guard WCSession.isSupported() else {
            log.error("WatchConnectivity not supported")
            return
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Rails refused this token (revoked, or unknown): forget it and ask the
    /// phone for a new one. A token received since is kept.
    func forget(_ refused: String) {
        guard token == refused else { return }
        let status = store.delete()
        token = nil
        log.notice("token refused, forgotten status=\(status)")
        ask()
    }

    /// Asks the phone for a token, once. While the phone's app is running, as a
    /// message it answers at once; otherwise, or if the message fails, as a
    /// queued transfer WatchConnectivity keeps until the phone's app next runs.
    /// Both at once minted two tokens.
    private func ask() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isReachable else { return queueAsk() }
        let ask = TokenHandoff.ask(watchName: WKInterfaceDevice.current().name)
        session.sendMessage(ask.userInfo, replyHandler: { @Sendable reply in
            guard case .token(let token)? = TokenHandoff(reply) else {
                // The phone keeps the ask and hands a token over once signed in.
                log.notice("the phone has no token yet")
                return
            }
            Task { @MainActor in self.received(token) }
        }, errorHandler: { @Sendable error in
            log.notice("ask message failed code=\((error as NSError).code), queueing it")
            Task { @MainActor in
                if self.token == nil { self.queueAsk() }
            }
        })
        log.notice("asked the phone for a token, by message")
    }

    /// The ask as a transfer, one at a time.
    private func queueAsk() {
        let session = WCSession.default
        if session.outstandingUserInfoTransfers.contains(where: { TokenHandoff($0.userInfo)?.kind == "ask" }) {
            log.notice("still waiting for the phone")
            return
        }
        session.transferUserInfo(TokenHandoff.ask(watchName: WKInterfaceDevice.current().name).userInfo)
        log.notice("asked the phone for a token")
    }

    private func received(_ token: String) {
        // A token is here: an ask still queued would mint another.
        for transfer in WCSession.default.outstandingUserInfoTransfers where TokenHandoff(transfer.userInfo)?.kind == "ask" {
            transfer.cancel()
        }
        guard token != self.token else { return }
        let status = store.save(token)
        if status == errSecSuccess {
            log.notice("token received")
        } else {
            // Kept for this run only, so a failing keychain shows in the log
            // rather than as a Watch that never connects.
            log.error("token received, keychain save failed status=\(status); kept until the app quits")
        }
        self.token = token
        receivedAt = Date()
    }
}

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        log.notice("activated state=\(activationState.rawValue) companion=\(session.isCompanionAppInstalled) error=\((error as NSError?)?.code ?? 0)")
        Task { @MainActor in
            if self.token == nil { self.ask() }
        }
    }

    // The phone's app came to the front: ask it directly.
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        log.notice("reachable=\(session.isReachable)")
        guard session.isReachable else { return }
        Task { @MainActor in
            if self.token == nil { self.ask() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        switch TokenHandoff(userInfo) {
        case .token(let token)?:
            Task { @MainActor in self.received(token) }
        case .signedOut(let sentAt)?:
            // Signed out on the phone: Rails revoked this token already,
            // unless it came after the sign-out was sent.
            let handoff = TokenHandoff.signedOut(sentAt: sentAt)
            Task { @MainActor in
                guard let token = self.token else { return }
                guard handoff.signsOut(tokenReceivedAt: self.receivedAt) else {
                    log.notice("a sign-out from before this token: kept")
                    return
                }
                self.forget(token)
            }
        default:
            log.error("received something other than a token")
        }
    }
}
