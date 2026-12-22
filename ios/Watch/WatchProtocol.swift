import Foundation

// The Watch's requests to Rails, made with its own token, and what Rails'
// answers mean. Compiled into the Watch app and the unit tests.

/// What the Watch asks Rails for. Each case is one fixed Rails path, as JSON.
enum WatchRequest: Sendable, Equatable {
    case list
    /// A thread's newest turns, or those before an entry (Conversation::Transcript).
    case thread(conversationId: Int, before: Int?)
    case decide(conversationId: Int, invocationId: Int, decision: Decision, version: String)
    case send(conversationId: Int, text: String, requestId: String)

    /// A request that may change something if it arrives, so a lost answer
    /// leaves its outcome unknown rather than failed.
    var changesSomething: Bool {
        switch self {
        case .list, .thread: false
        case .decide, .send: true
        }
    }

    /// Which request, for the logs: never its words.
    var kind: String {
        switch self {
        case .list: "list"
        case .thread: "thread"
        case .decide: "decide"
        case .send: "send"
        }
    }

    /// The request as Rails takes it: JSON, with the Watch's token as a Bearer
    /// and no cookie (docs/design.md, "The Watch, with its own token").
    func urlRequest(base: URL, token: String) -> URLRequest {
        var request: URLRequest
        switch self {
        case .list:
            request = URLRequest(url: base.appendingPathComponent("conversations.json"))
        case let .thread(conversationId, before):
            let url = base.appendingPathComponent("conversations/\(conversationId)/messages.json")
            request = URLRequest(url: before.map { url.appending(queryItems: [URLQueryItem(name: "before", value: String($0))]) } ?? url)
        case let .decide(conversationId, invocationId, decision, version):
            request = Self.post(base.appendingPathComponent("conversations/\(conversationId)/invocations/\(invocationId)/approval.json"),
                                ["decision": decision.rawValue, "version": version])
        case let .send(conversationId, text, requestId):
            request = Self.post(base.appendingPathComponent("conversations/\(conversationId)/submissions.json"),
                                ["content": text, "request_id": requestId])
        }
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private static func post(_ url: URL, _ body: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }
}

enum Decision: String, Sendable {
    case approve
    case deny
}

extension WatchRequest {
    /// A notice's button, as the Watch's own card or composer would ask it.
    init?(_ answer: NoticeAnswer) {
        switch answer {
        case let .decide(conversationId, invocationId, asked, version):
            guard let decision = Decision(rawValue: asked) else { return nil }
            self = .decide(conversationId: conversationId, invocationId: invocationId, decision: decision, version: version)
        case let .reply(conversationId, text, requestId):
            self = .send(conversationId: conversationId, text: text, requestId: requestId)
        }
    }
}

/// How far a request got. Only `answered` carries Rails' own answer.
enum Transport: Sendable, Equatable {
    /// Rails answered, with this status and body.
    case answered(status: Int, body: Data)
    /// It never reached Rails: nothing happened.
    case notSent(reason: String)
    /// It may have reached Rails, but its answer was lost.
    case unconfirmed(reason: String)
    /// The Watch stopped waiting for a read (its screen went away, or a newer
    /// load replaced it): nothing to show, and nothing changed.
    case cancelled
}

// A new decoder each time: a shared one would be shared mutable state.
enum WatchCoding {
    /// Rails writes snake_case.
    static var rails: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

// MARK: - Rails' JSON (docs/design.md, "The Watch, with its own token")

struct AgentRow: Codable, Sendable, Hashable, Identifiable {
    let conversationId: Int
    let name: String
    var id: Int { conversationId }
}

struct CardField: Codable, Sendable, Hashable {
    let label: String
    let text: String?
}

/// A waiting approval (Invocation::Card): every word the person decides on,
/// and the version that names exactly those words.
struct Card: Codable, Sendable, Hashable, Identifiable {
    let id: Int
    let conversationId: Int
    let agent: String
    let title: String
    @Words var recipients: [String]
    let fields: [CardField]
    let note: String?
    let state: String
    let decision: String?
    let version: String
    let expiresAt: String?
    /// Small enough to allow on the Watch; a larger card is answered on the phone.
    let small: Bool
    /// Whether this person may allow it from the Watch, and decline it: a card
    /// only the workspace's owner may allow is offered to a member to decline
    /// alone. Absent from an older Rails: as `small` says, and declinable.
    let approvable: Bool?
    let declinable: Bool?
    let error: String?

    var mayAllow: Bool { approvable ?? small }
    var mayDecline: Bool { declinable ?? true }
}

/// A list of words decoded leniently: a stray null or number is skipped, so
/// one odd card can't lose the whole list (Rails sends strings, Invocation::Card).
@propertyWrapper
struct Words: Codable, Sendable, Hashable {
    var wrappedValue: [String]

    init(wrappedValue: [String]) {
        self.wrappedValue = wrappedValue
    }

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var words: [String] = []
        while !container.isAtEnd {
            if try container.decodeNil() { continue }
            if let word = try? container.decode(String.self) {
                words.append(word)
            } else {
                _ = try container.decode(Skipped.self)
            }
        }
        wrappedValue = words
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }

    /// Any one JSON value, read past.
    private struct Skipped: Decodable {
        init(from decoder: Decoder) throws {}
    }
}

struct Listing: Codable, Sendable, Equatable {
    let agents: [AgentRow]
    let approvals: [Card]
}

/// One turn of a thread, as plain words: the person's (`user`) or the agent's (`assistant`).
struct ThreadMessage: Codable, Sendable, Hashable, Identifiable {
    let id: Int
    let role: String
    let text: String
    let at: String

    var fromPerson: Bool { role == "user" }
}

/// A thread's newest turns (Conversation::Transcript). `earlier` is the entry
/// the page above ends before; nil at the start of the thread.
struct ThreadPage: Codable, Sendable, Equatable {
    let conversationId: Int
    let agent: String
    let messages: [ThreadMessage]
    let earlier: Int?
}

/// Why Rails refused a message: too large, paused, a command only a page
/// runs. `message` is written for the person.
struct SendRefusal: Codable, Sendable, Equatable {
    let error: String
    let message: String
}

struct Acceptance: Codable, Sendable, Equatable {
    let conversationId: Int
    let requestId: String
    let accepted: Bool
}

// MARK: - What an answer means, failing closed

enum ListOutcome: Equatable, Sendable {
    case loaded(Listing)
    case signedOut
    case failed(String)
    /// The Watch stopped waiting: whatever was shown before still stands.
    case cancelled

    init(_ transport: Transport) {
        switch transport {
        case .answered(200, let body):
            if let listing = try? WatchCoding.rails.decode(Listing.self, from: body) { self = .loaded(listing) }
            else { self = .failed("The answer could not be read.") }
        case .answered(401, _): self = .signedOut
        case .answered(let status, _): self = .failed("The server answered \(status).")
        case .notSent(let reason), .unconfirmed(let reason): self = .failed(reason)
        case .cancelled: self = .cancelled
        }
    }
}

enum ThreadOutcome: Equatable, Sendable {
    case loaded(ThreadPage)
    case signedOut
    /// Not found: not the person's, or gone.
    case gone
    case failed(String)
    /// The Watch stopped waiting: whatever was shown before still stands.
    case cancelled

    init(_ transport: Transport) {
        switch transport {
        case .answered(200, let body):
            if let transcript = try? WatchCoding.rails.decode(ThreadPage.self, from: body) { self = .loaded(transcript) }
            else { self = .failed("The answer could not be read.") }
        case .answered(401, _): self = .signedOut
        case .answered(404, _): self = .gone
        case .answered(let status, _): self = .failed("The server answered \(status).")
        case .notSent(let reason), .unconfirmed(let reason): self = .failed(reason)
        case .cancelled: self = .cancelled
        }
    }
}

enum Refusal: String, Sendable {
    /// The card changed since it was shown: show it again before answering.
    case changed
    /// Too long to allow on the Watch.
    case phoneOnly = "phone_only"
    /// Someone answered it first, or it ran out of time.
    case answeredOrExpired = "answered_or_expired"
    /// Only the workspace's owner may answer it.
    case notTheApprover = "not_the_approver"
}

enum DecisionOutcome: Equatable, Sendable {
    /// Rails recorded this answer to this card.
    case decided(Card)
    case refused(Refusal, Card)
    case signedOut
    /// Nothing was recorded.
    case failed(String)
    /// It may have been recorded. Asking again with the same answer and
    /// version is safe: the same answer again is the answer already given.
    case unconfirmed(String)

    init(_ transport: Transport, asked decision: Decision) {
        switch transport {
        case .answered(200, let body):
            if let card = try? WatchCoding.rails.decode(Card.self, from: body), card.decision == decision.rawValue {
                self = .decided(card)
            } else {
                self = .unconfirmed("The answer did not confirm the decision.")
            }
        case .answered(let status, let body) where status == 409 || status == 403:
            if let card = try? WatchCoding.rails.decode(Card.self, from: body), let refusal = card.error.flatMap(Refusal.init(rawValue:)) {
                self = .refused(refusal, card)
            } else {
                self = .failed("The server refused it.")
            }
        case .answered(401, _): self = .signedOut
        case .answered(let status, _) where status >= 500: self = .unconfirmed("The server failed (\(status)).")
        case .answered(let status, _): self = .failed("The server answered \(status).")
        case .notSent(let reason): self = .failed(reason)
        case .unconfirmed(let reason): self = .unconfirmed(reason)
        // Only a read is ever cancelled (RailsClient); were a change, it may have arrived.
        case .cancelled: self = .unconfirmed("The answer was lost on the way.")
        }
    }
}

enum SendOutcome: Equatable, Sendable {
    /// The agent's server accepted the message under this id. Not a reply.
    case accepted(requestId: String)
    case signedOut
    case failed(String)
    /// It may have been accepted. Sending again with the same id and words is
    /// the same message, never a second one.
    case unconfirmed(String)

    init(_ transport: Transport, requestId: String) {
        switch transport {
        case .answered(202, let body):
            if let acceptance = try? WatchCoding.rails.decode(Acceptance.self, from: body), acceptance.accepted, acceptance.requestId == requestId {
                self = .accepted(requestId: requestId)
            } else {
                self = .unconfirmed("The answer did not confirm the message.")
            }
        case .answered(401, _): self = .signedOut
        case .answered(let status, _) where status >= 500: self = .unconfirmed("The agent may not have it (\(status)).")
        // Rails says why it refused (SubmissionsController#refuse): that, rather than its status.
        case .answered(let status, let body) where (400..<500).contains(status):
            if let refusal = try? WatchCoding.rails.decode(SendRefusal.self, from: body), !refusal.message.isEmpty {
                self = .failed(refusal.message)
            } else {
                self = .failed("The server answered \(status).")
            }
        case .answered(let status, _): self = .failed("The server answered \(status).")
        case .notSent(let reason): self = .failed(reason)
        case .unconfirmed(let reason): self = .unconfirmed(reason)
        case .cancelled: self = .unconfirmed("The answer was lost on the way.")
        }
    }
}

// MARK: - What the wrist feels

/// A tap on the wrist for what just happened, as Apple's haptic types mean
/// them (Haptics.swift plays it): done, refused or failed, worth trying
/// again, or something new to look at.
enum WatchHaptic: Sendable, Equatable {
    case success
    case failure
    case retry
    case notification
}

extension SendOutcome {
    var haptic: WatchHaptic {
        switch self {
        case .accepted: .success
        case .unconfirmed: .retry
        case .signedOut, .failed: .failure
        }
    }
}

extension DecisionOutcome {
    var haptic: WatchHaptic {
        switch self {
        case .decided: .success
        case .unconfirmed: .retry
        case .refused, .signedOut, .failed: .failure
        }
    }
}

extension ListOutcome {
    var listing: Listing? {
        if case .loaded(let listing) = self { return listing }
        return nil
    }
}

extension Listing {
    /// A card waits that did not when the Watch last looked. Nothing on the
    /// first look: every card is new then, and none is news.
    func hasNewCards(since earlier: Listing?) -> Bool {
        guard let earlier else { return false }
        return !Set(approvals.map(\.id)).subtracting(earlier.approvals.map(\.id)).isEmpty
    }
}

/// A load's outcome, as a screen that keeps its last good answer needs it.
protocol LoadOutcome: Equatable, Sendable {
    /// Something to show: a list or a thread.
    var hasContent: Bool { get }
    /// Why the load failed, to say above what is shown.
    var failure: String? { get }
    var isCancelled: Bool { get }
}

extension ListOutcome: LoadOutcome {
    var hasContent: Bool { listing != nil }
    var failure: String? { if case .failed(let reason) = self { return reason }; return nil }
    var isCancelled: Bool { self == .cancelled }
}

extension ThreadOutcome: LoadOutcome {
    var hasContent: Bool { if case .loaded = self { return true }; return false }
    var failure: String? { if case .failed(let reason) = self { return reason }; return nil }
    var isCancelled: Bool { self == .cancelled }
}

/// What a screen shows: its last good answer, kept through a failed load with
/// the failure said above it, and through a cancelled one with nothing said.
/// A failure no longer empties a good list, nor makes every card new again.
struct Shown<Outcome: LoadOutcome>: Equatable, Sendable {
    private(set) var outcome: Outcome?
    private(set) var problem: String?

    mutating func take(_ next: Outcome) {
        if next.isCancelled { return }
        if let failure = next.failure, outcome?.hasContent == true {
            problem = failure
            return
        }
        outcome = next
        problem = nil
    }
}

/// One load at a time, and none lost: a load asked for while one runs is
/// not dropped, but runs once more when that one ends.
struct SerialLoads: Sendable, Equatable {
    private(set) var running = false
    private var again = false

    /// Whether to start a load now. If one is running, it runs once more after.
    mutating func ask() -> Bool {
        if running {
            again = true
            return false
        }
        running = true
        return true
    }

    /// Whether to load once more, because someone asked while this one ran.
    mutating func finished() -> Bool {
        if again {
            again = false
            return true
        }
        running = false
        return false
    }
}

/// A new id for a new message: the edit of a message is a new message.
/// Rails accepts letters, digits, `_ . : -`, up to 128 (Agent::Access.valid_id?).
func newRequestId() -> String { "watch-\(UUID().uuidString.lowercased())" }
