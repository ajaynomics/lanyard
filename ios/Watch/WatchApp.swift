import SwiftUI

@main
struct WatchApp: App {
    @StateObject private var inbox = Inbox()

    init() {
        PhoneLink.shared.start()
        // Before launch ends, so a notice's button that opened the app is heard.
        NoticeDesk.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            InboxView()
                .environmentObject(inbox)
                .environmentObject(PhoneLink.shared)
                .environmentObject(NoticeDesk.shared)
        }
    }
}

/// What the Watch last heard from Rails: the agents to write to and the
/// cards waiting. Read again on demand; never answered from a stale copy.
@MainActor
final class Inbox: ObservableObject {
    /// The last good list, kept through a failed or cancelled load.
    @Published private(set) var shown = Shown<ListOutcome>()
    var outcome: ListOutcome? { shown.outcome }
    /// Why the latest load failed, said above the list it left in place.
    var problem: String? { shown.problem }
    @Published private(set) var loading = false
    private var loads = SerialLoads()

    /// One load at a time: launch and a token arriving can both ask at once.
    /// One asked for while a load runs is not dropped: it runs once more after.
    func refresh() async {
        guard loads.ask() else { return }
        loading = true
        repeat {
            let earlier = outcome?.listing
            shown.take(ListOutcome(await Rails.send(.list)))
            // A card that came in since the last look, as a notice would say.
            if outcome?.listing?.hasNewCards(since: earlier) == true { WatchHaptic.notification.play() }
        } while loads.finished()
        loading = false
    }
}
