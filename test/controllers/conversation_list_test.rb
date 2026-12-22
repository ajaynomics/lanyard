require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/query_count_helper"

# The list of agents, one row per agent's thread (ConversationsController#index),
# the sidebar beside a thread, and how archiving moves them between the two.
class ConversationListTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include QueryCountHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    # Each row here is an agent the test makes, not the starter.
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @user.made_agents.destroy_all
  end
  teardown { remove_sidecar_settings }

  test "the list takes its search, sort and filter from the address" do
    lisbon = conversation("Trip to Lisbon", last_message_at: 2.days.ago, listed_at: 2.days.ago)
    conversation("Groceries")
    conversation("Lisbon again", archived_at: 1.day.ago)

    get conversations_path(q: "lisbon")
    assert_select ".conversation-row__name", count: 1, text: "Trip to Lisbon"
    assert_select "input[name=q][value=lisbon]"

    get conversations_path(q: "lisbon", filter: "all", sort: "title")
    assert_select ".conversation-row__link", count: 2
    assert_select ".conversation-row__name", text: "Lisbon again"
    assert_select "select[name=sort] option[selected][value=title]"
    assert_select "select[name=filter] option[selected][value=all]"
    assert_select ".conversation-row__badge", text: "Archived"
    assert_select "form[action=?] button", conversation_archive_path(lisbon), text: "Archive"

    get conversations_path(filter: "nonsense", sort: "nonsense")
    assert_response :success
    assert_select ".conversation-row__link", count: 2
  end

  test "words search one chosen agent's messages a batch at a time, and older ones by a link" do
    weekend = conversation("Weekend")
    weekend.messages.create!(entry_id: 1, entry_key: "1", role: "assistant", content: "Try the pastéis in Belém")
    conversation("Groceries").messages.create!(entry_id: 1, entry_key: "1", role: "user", content: "Pastéis too")

    get conversations_path(q: "pastéis")
    assert_select ".conversation-row", count: 0

    get conversations_path(q: "pastéis", agent_id: weekend.agent_id)
    assert_select ".conversation-row__name", count: 1, text: "Weekend"
    assert_select "select[name=agent_id] option[selected][value=?]", weekend.agent_id.to_s
    assert_select "a", text: "Search older messages", count: 0

    Message.insert_all!((2..Agent::MessageSearch::BATCH + 1).map do |id|
      { conversation_id: weekend.id, entry_id: id, entry_key: id.to_s, role: "user", content: "New words" }
    end)
    get conversations_path(q: "pastéis", agent_id: weekend.agent_id)
    assert_select ".conversation-row", count: 0
    assert_select "a[href*='before=']", text: "Search older messages"
    get css_select("a[href*='before=']").sole["href"]
    assert_select ".conversation-row__name", count: 1, text: "Weekend"
    assert_select "a", text: "Search older messages", count: 0

    get conversations_path(q: "pastéis", agent_id: create_user(name: "Someone else").agents.sole.id)
    assert_response :not_found
  end

  test "every match in a workspace is rendered in one response" do
    31.times { |index| conversation("Talk #{index}", last_message_at: index.minutes.ago, listed_at: index.minutes.ago) }
    get conversations_path(q: "talk", filter: "active")
    assert_select ".conversation-row", count: 31
    assert_select "turbo-frame[loading=lazy]", count: 0
  end

  test "each row shows its newest words, a person's or a reply's, without tool markers; a new agent says it has none" do
    choose_the_list
    trip = conversation("Trip")
    trip.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Book Lisbon")
    trip.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "Booked the\n**Friday** flight.[tool: book]")
    trip.messages.create!(entry_key: "3", entry_id: 3, role: "toolResult", content: "ok", tool_call_id: "c")
    heard = conversation("Heard")
    heard.messages.create!(entry_key: "4", entry_id: 4, role: "user",
      content: Conversation.received("Welcome aboard", from: "Maya in All Talk", via: "Campfire", answer: "Use campfire_say."))
    heard.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "[tool: campfire_say]", tool_calls: [ { "id" => "c", "name" => "campfire_say" } ])
    heard.messages.create!(entry_key: "6", entry_id: 6, role: "toolResult", content: "posted", tool_call_id: "c")
    conversation("Fresh")

    get conversations_path
    assert_includes response.body, %(signed-stream-name="#{Turbo::StreamsChannel.signed_stream_name([ @user.personal_workspace, :conversations ])}"),
      "rows update live"
    assert_select "#row_conversation_#{trip.id} .conversation-row__preview", "Booked the Friday flight."
    assert_select "#row_conversation_#{heard.id} .conversation-row__preview", "Maya in All Talk: Welcome aboard"
    assert_select ".conversation-row__preview", "No messages yet"
  end

  test "an empty list says why" do
    choose_the_list
    get conversations_path
    assert_select ".agent-group__empty", text: "No agents yet. Make your first."
    assert_select ".agent-group__empty a[href=?]", new_agent_path(workspace_id: @user.personal_workspace.id)
    get conversations_path(filter: "waiting")
    assert_select ".ui-marker", text: "Nothing is waiting for you."
    # Branches are no longer offered; an old link to the filter shows the active list.
    get conversations_path(filter: "branched")
    assert_select ".ui-marker", text: "No agents yet. Make your first."
    assert_select "option[value=branched]", count: 0
    get conversations_path(filter: "archived")
    assert_select ".ui-marker", text: "Nothing archived."
    get conversations_path(q: "zebra", filter: "all")
    assert_select ".ui-marker", text: /Nothing matches “zebra”\./
    assert_select ".ui-marker a[href=?]", conversations_path(filter: "all", lens: "list"), text: "Clear"
  end

  test "archive and unarchive go back to the page they came from" do
    talk = conversation("Talk")
    back = conversations_path(filter: "all", q: "ta")

    post conversation_archive_path(talk), headers: { "Referer" => "http://www.example.com#{back}" }
    assert_redirected_to back
    assert talk.reload.archived?

    delete conversation_archive_path(talk)
    assert_redirected_to conversation_path(talk)
    assert_not talk.reload.archived?
  end

  test "another person's agent cannot be archived or unarchived" do
    theirs = create_user(name: "Mallory").agents.sole
    other = theirs.conversation

    post conversation_archive_path(other)
    assert_response :not_found
    delete conversation_archive_path(other)
    assert_response :not_found
    assert_not other.reload.archived?
  end

  test "sending a message unarchives the conversation" do
    talk = conversation("Talk", archived_at: 1.day.ago)
    stub_request(:post, "#{SIDECAR}/v1/conversations/#{talk.durable_id}/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/#{talk.durable_id}/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    post conversation_submissions_path(talk), params: { content: "Back again", request_id: "m-1" }

    assert_not talk.reload.archived?
  end

  test "the sidebar lists every active thread at once" do
    archived = conversation("Put away", archived_at: 1.day.ago)
    talks = 31.times.map { |index| conversation("Talk #{index}", last_message_at: index.minutes.ago, listed_at: index.minutes.ago) }
    current = talks.first
    stub_page_load(current)

    get conversation_path(current)

    assert_select ".chat-sidebar .conversation-row", count: 31
    assert_select ".chat-sidebar #row_conversation_#{current.id} [aria-current=page]"
    assert_select ".chat-sidebar #row_conversation_#{archived.id}", count: 0
    assert_select ".chat-sidebar turbo-frame[loading=lazy]", count: 0
    assert_select "#chat_actions form[action=?] button", conversation_archive_path(current), text: "Archive agent"
    assert_select "#chat_actions a[href=?]", agent_path(current.agent), text: "#{current.agent} settings"
    assert_select ".chat-sidebar__account button", text: "Sign out"

    current.archive
    get conversation_path(current)
    assert_select "#chat_actions button", text: "Unarchive agent"
  end

  test "the list costs the same number of queries for two conversations as for twelve" do
    2.times { |index| conversation("Talk #{index}", status: "waiting", branches_count: 1) }
    get conversations_path(filter: "all")

    baseline = queries_in { get conversations_path(filter: "all") }
    10.times { |index| conversation("More #{index}", archived_at: 1.day.ago, branches_count: 2) }

    assert_same_queries(baseline) { get conversations_path(filter: "all") }
    assert_select ".conversation-row", count: 12
  end

  # A waiting thread whose card has run out, or that has none, still says what it waits for:
  # its newest card asking the person, looked up for every such row at once.
  test "a thread's sidebar costs the same number of queries for two waiting agents as for twelve" do
    current = conversation("Current")
    stub_page_load(current)
    waiting_rows = ->(range) { range.each { |index| waiting("Waits #{index}", ("Lunch #{index}?" if index.even?)) } }
    waiting_rows.(0...2)
    get conversation_path(current)

    baseline = queries_in { get conversation_path(current) }
    waiting_rows.(2...12)

    assert_same_queries(baseline) { get conversation_path(current) }
    assert_select ".chat-sidebar .conversation-row[data-standing=needs_you]", count: 12
    assert_select ".chat-sidebar .conversation-row__preview", text: "Lunch 10?"
    assert_select ".chat-sidebar .conversation-row__marker[title=?]", "Needs you: Lunch 10?"
    assert_select ".chat-sidebar .conversation-row__marker[title=?]", "Needs you: waiting for your answer", count: 6
  end

  # A card saved before cards kept what they ask works it out from the agent's tools,
  # which the list's own copy of the agent has not loaded.
  test "a waiting thread's newest card says what it asks even when that reads more of its agent" do
    current = conversation("Current")
    stub_page_load(current)
    waiting("Waits", "Lunch?")
    Invocation.where(digest: "Lunch?").sole.update_columns(asked: nil) # tenancy-ok: the card this test made

    get conversation_path(current)

    assert_response :success
    assert_select ".chat-sidebar .conversation-row__preview", text: "Lunch?"
  end

  test "opening a thread reads it; Turbo fetching it ahead of a click does not, and a reply seen as it arrives is read too" do
    talk = conversation("Talk")
    talk.update!(replied_at: 1.minute.ago)
    stub_page_load(talk)

    get conversation_path(talk), headers: { "X-Sec-Purpose" => "prefetch" }
    assert talk.reload.unread?
    assert_select "#messages[data-reading-unseen-value=true]", 1, "the page reads it once shown"
    get conversation_path(talk)
    assert_not talk.reload.unread?
    assert_select "#messages[data-reading-url-value=?][data-reading-unseen-value=false]", conversation_reading_path(talk)

    travel 1.minute
    talk.update!(replied_at: Time.current)
    assert talk.unread?
    travel 1.second
    post conversation_reading_path(talk)
    assert_response :no_content
    assert_not talk.reload.unread?
  end

  test "another person's thread can't be marked read" do
    other = create_conversation(create_user(name: "Sam").agents.sole)
    post conversation_reading_path(other)
    assert_response :not_found
  end

  private
    # An agent named `name`, made like the starter, and its thread, admitted.
    def conversation(name, **attributes)
      @count = @count.to_i + 1
      @user.start_agent(name).conversation.tap { it.update_columns(durable_id: "d-#{@count}", **attributes) }
    end

    # A waiting thread; with a question, its newest card asking the person asked it, after an older one,
    # and both have run out; a later card has been answered. The status goes last: a new card sets the thread's own.
    def waiting(name, question)
      conversation(name).tap do |thread|
        [ [ "Earlier #{@count}?", "awaiting_person" ], [ question, "awaiting_person" ], [ "Done #{@count}?", "succeeded" ] ].each.with_index do |(asked, state), index|
          thread.invocations.create!(task_id: "7", call_id: "toolu_#{@count}_#{index}", tool_name: "ask_person",
            arguments: { "question" => asked }, digest: asked, state:, expires_at: 1.minute.ago)
        end if question
        thread.update_columns(status: "waiting")
      end
    end

    def stub_page_load(conversation)
      stub_request(:get, "#{SIDECAR}/v1/conversations/#{conversation.durable_id}/entries").with(query: hash_including({}))
        .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/conversations/#{conversation.durable_id}").with(query: hash_including({}))
        .to_return(body: { status: "idle" }.to_json)
    end
end
