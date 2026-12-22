import SwiftUI

/// Opens the composer for one agent, from its thread or a notice's Reply.
struct Reply: Hashable {
    let agent: AgentRow
}

/// One agent's thread: its newest turns as plain words, earlier ones on
/// demand, then Reply. Read straight from Rails with the Watch's token, and
/// read again each time it shows, when the Watch wakes, or on Refresh; reading
/// it here leaves it unread on the phone.
struct ThreadView: View {
    let agent: AgentRow
    @Environment(\.scenePhase) private var scenePhase

    /// The last good page, kept through a failed or cancelled load.
    @State private var shown = Shown<ThreadOutcome>()
    /// Turns loaded from earlier pages, oldest first, above the newest page.
    @State private var earlierMessages: [ThreadMessage] = []
    @State private var earlier: Int?
    @State private var loading = false
    /// Why the last Earlier failed, said by its button.
    @State private var earlierProblem: String?
    /// Which load is current: an Earlier page asked for before a reload
    /// belongs to the thread as it was, and is dropped.
    @State private var generation = 0

    var body: some View {
        List {
            if let problem = shown.problem {
                Text("Couldn't refresh. \(problem)").foregroundStyle(.red)
            }
            switch shown.outcome {
            case .loaded(let page):
                if let earlier {
                    if let earlierProblem {
                        Text("Couldn't load earlier. \(earlierProblem)").foregroundStyle(.red)
                    }
                    Button(loading ? "Loading…" : "Earlier") { loadEarlier(before: earlier) }.disabled(loading)
                }
                if page.messages.isEmpty && earlierMessages.isEmpty {
                    Text("Nothing here yet").foregroundStyle(.secondary)
                }
                ForEach(earlierMessages + page.messages) { message in
                    VStack(alignment: .leading) {
                        Text(message.fromPerson ? "You" : page.agent).font(.footnote).foregroundStyle(.secondary)
                        Text(message.text)
                    }
                }
            case .signedOut:
                Text(Reconnect.message)
            case .gone:
                Text("This thread is not here any more.").foregroundStyle(.secondary)
            case .failed(let reason):
                Text("Couldn't load. \(reason)").foregroundStyle(.red)
            case .cancelled, nil:
                ProgressView()
            }
            NavigationLink("Reply", value: Reply(agent: agent))
                .accessibilityIdentifier("reply")
            Button(loading ? "Loading…" : "Refresh") {
                Task { await self.load() }
            }
            .disabled(loading)
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(title)
        // Each time it shows, coming back from Reply too: SwiftUI starts the
        // task again when the view reappears.
        .task { await load() }
        // Back on the wrist: replies may have come while it was down.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !loading { Task { await self.load() } }
        }
    }

    /// The agent's name from the thread itself: a notice opens it by id alone.
    private var title: String {
        if case .loaded(let page) = shown.outcome { return page.agent }
        return agent.name
    }

    private func load() async {
        generation += 1
        let current = generation
        loading = true
        let next = ThreadOutcome(await Rails.send(.thread(conversationId: agent.conversationId, before: nil)))
        // A newer load is running: its answer is the one to show.
        guard current == generation else { return }
        shown.take(next)
        // A new newest page starts the thread again; a failed one keeps what was read.
        if case .loaded(let page) = next {
            earlierMessages = []
            earlier = page.earlier
            earlierProblem = nil
        }
        loading = false
    }

    private func loadEarlier(before entry: Int) {
        let current = generation
        loading = true
        earlierProblem = nil
        Task {
            let older = ThreadOutcome(await Rails.send(.thread(conversationId: self.agent.conversationId, before: entry)))
            // Reloaded meanwhile: this page sat above a thread no longer shown.
            guard current == self.generation else { return }
            switch older {
            case .loaded(let page):
                self.earlierMessages = page.messages + self.earlierMessages
                self.earlier = page.earlier
            case .failed(let reason):
                self.earlierProblem = reason
            case .signedOut, .gone:
                self.shown.take(older)
            case .cancelled:
                break
            }
            self.loading = false
        }
    }
}
