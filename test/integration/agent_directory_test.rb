require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# The list's cards (/conversations) are a directory of the person's assistants: a card each,
# grouped by workspace as the list was, that opens her thread. Bob is in his
# own workspace and Acorn, which Alice owns; Cedar is Carol's alone.
class AgentDirectoryTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  setup do
    install_sidecar_settings
    @alice = create_user(name: "Alice")
    @carol = create_user(name: "Carol")
    @acorn = Workspace.create!(name: "Acorn")
    @acorn.memberships.create!(user: @alice, role: "owner")
    @cedar = Workspace.create!(name: "Cedar")
    @cedar.memberships.create!(user: @carol, role: "owner")
    @ada = @alice.start_agent("Ada", workspace: @acorn, title: "Bookkeeper")
    @ada.update!(phone_number: "6045550123")
    @cy = @carol.start_agent("Cypress", workspace: @cedar)
    @bob = create_user(name: "Bob")
    @acorn.memberships.create!(user: @bob, role: "member")
    @own = @bob.personal_workspace.agents.sole
    sign_in_via_ajent(subject: "sub-bob", email: "bob@example.com", name: "Bob")
  end
  teardown { remove_sidecar_settings }

  test "home is a card for each of the person's assistants, grouped by workspace, each opening her thread" do
    waiting(@ada, "Which day suits?")
    waiting(@ada, "Which hotel?")
    replied(@ada.conversation, at: 1.minute.ago)
    replied(@cy.conversation, at: 1.minute.ago)

    get conversations_path
    assert_response :success

    assert_select "title", "Your office · #{app_name}"
    assert_select "h1", "Your office"
    assert_select ".agent-directory__intro", "Who works for you, and what they need from you."
    assert_equal [ "Yours", "Acorn" ], css_select(".agent-directory__workspace").map { it.text.squish }

    assert_select "##{dom_id(@ada, :card)}" do
      assert_select ".agent-card__name", "Ada"
      assert_select ".agent-card__role", "Bookkeeper"
      assert_select ".agent-card__contact", text: /Text\s*\(604\) 555-0123/
      assert_select ".agent-card__contact", text: /No email yet/
      assert_select ".agent-card__needs", "Needs you · 2"
      assert_select ".agent-card__week h4", "This week"
      assert_select ".agent-card__week li", "Replied"
      assert_select "a.agent-card__open[href=?]", conversation_path(@ada.conversation), text: "Open"
    end
    assert_select "##{dom_id(@own, :card)}" do
      assert_select ".agent-card__role", "Office assistant"
      assert_select ".agent-card__contact", text: /No number yet/
      assert_select ".agent-card__needs", "Nothing waiting on you"
      assert_select ".agent-card__week", "Nothing yet this week."
      assert_select "a.agent-card__open[href=?]", conversation_path(@own.conversation)
    end
    assert_select ".agent-card", count: 2
    assert_no_match "Cypress", response.body
    assert_no_match "Cedar", response.body
  end

  test "a card shows her email address where she has one" do
    install_email_settings
    get conversations_path

    assert_select "##{dom_id(@ada, :card)} .agent-card__contact", text: /Email\s*#{Regexp.escape(@ada.email_address)}/
  ensure
    remove_email_settings
  end

  test "this week shows her three latest items, newest first: replies by thread and tasks she finished" do
    branch = @ada.conversation.branches.create!(agent: @ada, title: "Hotel shortlist", request_id: "r-branch")
    replied(@ada.conversation, at: 3.hours.ago)
    replied(branch, at: 2.hours.ago)
    finished_task(@ada.conversation, peer: "acme/rowan", at: 1.hour.ago)
    finished_task(@ada.conversation, peer: "acme/sage", at: 4.hours.ago)
    replied(@ada.conversation, at: 2.weeks.ago)

    get conversations_path

    assert_equal [ "Finished a task for acme/rowan", "Replied in “Hotel shortlist”", "Replied" ],
      css_select("##{dom_id(@ada, :card)} .agent-card__week li").map { it.text.squish }
  end

  # Which cards wait on the person is read as the list always read it (User#needs_you), and that resolves
  # each waiting card's tools on its own; this guards what the cards add.
  test "the page's queries don't grow with its cards" do
    waiting(@ada, "Which day suits?")
    replied(@ada.conversation, at: 1.hour.ago)
    get conversations_path
    queries = count_queries { uncached_home }

    3.times do |n|
      agent = @bob.start_agent("Helper #{n}")
      replied(agent.conversation, at: 1.hour.ago)
      finished_task(agent.conversation, peer: "acme/peer-#{n}", at: 1.hour.ago)
    end

    get conversations_path
    assert_queries_count(queries) { uncached_home }
    assert_select ".agent-card", count: 5
  end

  test "with no assistants, home says so and offers to hire the first" do
    [ @own, @ada ].each { it.conversation.update!(archived_at: Time.current) }

    get conversations_path

    assert_select ".agent-card", count: 0
    assert_select ".agent-directory__empty h2", "No one works here yet."
    assert_select ".agent-directory__empty p", "Brief your first assistant once, like a new hire. She keeps your notes, drafts your replies and asks before anything new."
    assert_select ".agent-directory__empty a[href=?]", new_agent_path(workspace_id: @bob.personal_workspace.id), text: "Hire your first"
  end

  test "search, the list and the chart still show the agents' threads" do
    get conversations_path(q: "Ada")
    assert_select ".agent-card", count: 0
    assert_select ".conversation-row a[href=?]", conversation_path(@ada.conversation)

    get conversations_path(lens: "list")
    assert_select ".agent-card", count: 0
    assert_select ".conversation-row", count: 2

    get conversations_path
    assert_select ".agent-card", count: 0, message: "the list chosen stays chosen"
    get conversations_path(lens: "cards")
    assert_select ".agent-card", count: 2
    assert_select "#new_agent[href=?]", new_agent_path(workspace_id: @bob.personal_workspace.id)
    assert_select "input[type=search]"
  end

  test "every lens has the same heading, subtitle and title, so switching doesn't move the page" do
    %w[ cards list chart ].each do |lens|
      get conversations_path(lens:)
      assert_select "title", "Your office · #{app_name}"
      assert_select "h1", "Your office"
      assert_select ".agent-directory__intro", "Who works for you, and what they need from you."
    end
  end

  private
    # The test's connection keeps its query cache from one request to the next; a page reads afresh.
    def uncached_home
      ActiveRecord::Base.connection.clear_query_cache
      get conversations_path
    end

    def count_queries
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
      count
    end

    def app_name = Brand.install.name

    def waiting(agent, question)
      agent.conversation.invocations.create!(task_id: "7", call_id: "toolu_#{question.hash.abs}", tool_name: "ask_person",
        arguments: { "question" => question }, digest: question, state: "awaiting_person", expires_at: 1.day.from_now)
    end

    def replied(conversation, at:)
      entry = conversation.messages.maximum(:entry_id).to_i + 1
      conversation.messages.create!(entry_key: "e#{entry}", entry_id: entry, role: "assistant", content: "Done.", created_at: at)
    end

    def finished_task(conversation, peer:, at:)
      conversation.peer_tasks.create!(task_id: "t-#{peer}", peer: peer, direction: "inbound", state: "TASK_STATE_COMPLETED", updated_at: at)
    end
end
