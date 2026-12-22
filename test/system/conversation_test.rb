require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A real browser against Falcon. The sidecar is stubbed at Rails' HTTP client
# (WebMock, in this process); the sidecar's own suite runs the real runtime.
class ConversationTest < ApplicationSystemTestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.user.update!(show_work: true) # these walk the work too: thinking, each step in full
    @conversation = create_conversation(@agent)
    payload = invocation_payload(@conversation, tool: "ask_person", arguments: { "question" => "Tea or coffee?", "options" => %w[ Tea Coffee ] }, call_id: "call_1")
    Invocation.receive(@conversation, task_id: 7, call_id: "call_1", tool: "ask_person", arguments: payload[:arguments], digest: payload[:digest])
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [
        { id: "1", entryId: 1, role: "user", content: "Help me choose a drink" },
        { id: "2", entryId: 2, role: "assistant", content: "**Happy to.**[tool: ask_person]", toolCalls: [ { id: "call_1", name: "ask_person" } ] }
      ], cursor: 2, more: false }.to_json)
    @conversation.sync_quietly
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "between a phone and the sidebar's width, Agents opens the list as a side panel over the thread; Escape and the backdrop close it" do
    other = create_conversation(@agent.user.personal_workspace.agents.create!(user: @agent.user, name: "Researcher", instructions: "Research.", model: @agent.model), durable_id: "13")
    page.current_window.resize_to(700, 900)
    visit conversation_path(@conversation)
    assert_no_selector ".chat-sidebar", visible: true
    assert_no_selector ".chat__back", visible: true
    click_on "Agents"
    within("dialog#agents_panel[open]") { assert_selector ".conversation-row__link[aria-current=page] .ui-avatar" }
    find("dialog#agents_panel").send_keys(:escape)
    assert_no_selector "dialog#agents_panel[open]"

    click_on "Agents"
    page.driver.browser.action.move_to_location(600, 400).click.perform # the backdrop, right of the panel
    assert_no_selector "dialog#agents_panel[open]"

    click_on "Agents"
    within("dialog#agents_panel") { click_on "Researcher" }
    assert_current_path conversation_path(other)
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "the side panel slides out as it slid in, holds the thread behind it still, closes on a swipe, and works after a visit and Back" do
    other = create_conversation(@agent.user.personal_workspace.agents.create!(user: @agent.user, name: "Researcher", instructions: "Research.", model: @agent.model), durable_id: "13")
    page.current_window.resize_to(700, 900)
    visit conversation_path(@conversation)
    click_on "Agents"
    assert_selector "dialog#agents_panel[open][data-shown]"
    assert_equal "hidden", evaluate_script("getComputedStyle(document.querySelector('.chat__viewport')).overflowY"), "the thread behind can't scroll"

    # Esc takes the slide away first; the dialog leaves once it has slid out.
    assert_equal [ true, false ], evaluate_script(<<~JS)
      (() => { const d = document.getElementById("agents_panel"); d.dispatchEvent(new Event("cancel", { cancelable: true })); return [d.open, "shown" in d.dataset] })()
    JS
    assert_no_selector "dialog#agents_panel[open]"
    assert_equal "auto", evaluate_script("getComputedStyle(document.querySelector('.chat__viewport')).overflowY")

    click_on "Agents"
    assert_selector "dialog#agents_panel[data-shown]"
    swipe = ->(to) { execute_script(<<~JS) }
      const d = document.getElementById("agents_panel"), at = (type, x) => d.dispatchEvent(new PointerEvent(type, { pointerType: "touch", clientX: x, clientY: 300, bubbles: true }))
      at("pointerdown", 250); at("pointermove", #{to}); at("pointerup", #{to})
    JS
    swipe.(220)
    assert_selector "dialog#agents_panel[open][data-shown]"
    assert_equal "", evaluate_script("document.getElementById('agents_panel').style.translate"), "a short swipe springs back"
    swipe.(60)
    assert_no_selector "dialog#agents_panel[open]"

    click_on "Agents"
    within("dialog#agents_panel") { click_on "Researcher" }
    assert_current_path conversation_path(other)
    click_on "Agents"
    assert_selector "dialog#agents_panel[open][data-shown]"
    find("dialog#agents_panel").send_keys(:escape)
    assert_no_selector "dialog#agents_panel[open]"

    go_back
    assert_current_path conversation_path(@conversation)
    # Back changes the URL before Turbo restores the thread and finishes its transition.
    assert_selector "html:not([aria-busy=true]) .chat__title", text: @conversation.to_s, exact_text: true
    assert_no_selector "dialog#agents_panel[open]"
    click_on "Agents"
    assert_selector "dialog#agents_panel[open][data-shown]"
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "the person reads the conversation, answers the agent's question, and sends a message" do
    visit conversation_path(@conversation)

    assert_selector ".ui-bubble", text: "Help me choose a drink"
    assert_selector ".ui-markdown strong", text: "Happy to."
    assert_selector ".question .ui-card__title", text: "Tea or coffee?"

    find(".question__option", text: "Coffee").click
    click_on "Answer"
    assert_selector ".ui-trace[data-status=running]", text: "Running ask person…"
    assert_equal [ "Coffee" ], @conversation.invocations.sole.answer.selections

    submitted = Queue.new
    submit = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return {
      submitted << true
      { status: 202, body: { id: 3 }.to_json }
    }
    # Answered, the agent works again, though the sidecar still holds the wait:
    # the composer's stop square says so, and the header says nothing.
    assert_selector ".chat__status[data-status=running]", text: ""
    assert_selector ".composer__stop"
    find("#composer textarea").fill_in(with: "Thanks!")
    click_on "Queue"
    # Shown at once, last, until its committed copy arrives.
    assert_selector "#messages > [data-pending]:last-child", text: "Thanks!"
    assert_selector "#composer textarea" do |box| box.value.empty? end
    take_request(submitted, "the queued submission to reach the sidecar")
    assert_requested submit
  end

  test "a paused refusal refills the box and a Turbo refresh keeps the request ID for Enter" do
    branch = @agent.conversations.create!(parent: @conversation, durable_id: "13", request_id: "r-13")
    @agent.update!(paused_at: Time.current)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/13(?:/entries)?(?:\?|\z)})
      .to_return(body: { status: "idle", pendingInputs: [], entries: [], cursor: nil, more: false }.to_json)
    sent = Queue.new
    submit = stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return { |request|
      sent << JSON.parse(request.body)
      { status: 202, body: { id: 3, status: "placed" }.to_json }
    }
    visit conversation_path(branch)
    wait_for_live_updates
    request_id = find("#composer_request_id", visible: :all).value
    page.execute_script(<<~JS)
      document.querySelector("#composer").addEventListener("turbo:submit-end", ({ detail }) => {
        document.documentElement.dataset.refusalStatus = detail.fetchResponse?.statusCode
      }, { once: true })
    JS

    text = "Book the room for ten"
    find("#composer textarea").send_keys(text, :enter)
    assert_selector "html[data-refusal-status='409']"
    assert_selector "#composer_error", text: "Resume it, then send again"
    assert_equal text, find("#composer textarea").value
    assert_equal request_id, branch.submissions.sole.request_id
    assert_not_requested submit

    page.execute_script(<<~JS)
      document.addEventListener("turbo:morph", () => { document.documentElement.dataset.composerRefreshed = "" }, { once: true })
      Turbo.session.refresh(document.baseURI, { method: "morph" })
    JS
    assert_selector "html[data-composer-refreshed]"
    assert_equal text, find("#composer textarea").value
    assert_equal request_id, find("#composer_request_id", visible: :all).value

    @agent.update!(paused_at: nil)
    find("#composer textarea").send_keys(:enter)
    assert_equal request_id, sent.pop(timeout: Capybara.default_max_wait_time).fetch("requestId")
    assert_requested submit, times: 1
    assert_equal "", find("#composer textarea").value
    assert_selector "#composer_request_id:not([value='#{request_id}'])", visible: :all
  end

  test "a committed send without an answer keeps its echo, then its bubble makes the composer ready for different words" do
    text = "Are you there?"
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "idle", pendingInputs: [] }.to_json)
    entries = []
    sent = Queue.new
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return { { body: { entries: entries, cursor: entries.last&.fetch(:entryId) || 2, more: false }.to_json } }
    submit = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      input = JSON.parse(request.body)
      entry_id = entries.size + 3
      entries = entries + [ { id: entry_id.to_s, entryId: entry_id, role: "user", content: input.fetch("content"),
                              requestId: input.fetch("requestId"), author: input.fetch("author") } ]
      sent << input
      { status: 202, body: { id: entry_id, status: "placed" }.to_json }
    }
    @conversation.sync_quietly
    visit conversation_path(@conversation)
    wait_for_live_updates
    wait_for_ready_composer
    request_id = find("#composer_request_id", visible: :all).value
    page.execute_script(<<~JS, text)
      const [words] = arguments
      const form = document.querySelector("#composer")
      const held = window.heldComposerStreams = []
      const hold = new AbortController
      addEventListener("turbo:before-stream-render", event => {
        const stream = event.target
        if (stream.getAttribute("target") !== "messages" || !stream.templateContent.textContent.includes(words)) return
        event.preventDefault()
        held.push(stream.outerHTML)
      }, { signal: hold.signal })
      window.releaseComposerStreams = () => { hold.abort(); held.forEach(stream => Turbo.renderStreamMessage(stream)) }

      // Match the actual Turbo fetch for this form, not a URL or an incidental request.
      form.addEventListener("turbo:before-fetch-request", ({ detail: { fetchOptions } }) => {
        const fetch = window.fetch
        window.fetch = async (resource, options) => {
          if (options?.signal !== fetchOptions.signal) return fetch.call(window, resource, options)
          window.fetch = fetch
          const response = await fetch.call(window, resource, options)
          document.documentElement.dataset.droppedSubmitStatus = response.status
          if (response.status !== 200) return response
          throw new DOMException("Test: response lost after commit", "AbortError")
        }
      }, { once: true })
      form.addEventListener("turbo:submit-end", ({ detail }) => {
        if (!detail.fetchResponse) document.documentElement.dataset.noSubmitResponse = ""
      }, { once: true })
    JS

    find("#composer textarea").fill_in(with: text)
    find("#composer button[value=followUp]").click
    assert_equal request_id, sent.pop(timeout: Capybara.default_max_wait_time)&.fetch("requestId"), "Rails dispatched the first send"
    assert_selector "html[data-dropped-submit-status]"
    assert_equal "200", find("html")["data-dropped-submit-status"], "Rails accepted the real Turbo submission"
    assert_selector "html[data-no-submit-response]"
    assert @conversation.submissions.find_by!(request_id: request_id).accepted_at
    committed = @conversation.messages.find_by!(request_id: request_id, role: "user", author: @agent.user)
    committed_selector = "#messages > ##{ActionView::RecordIdentifier.dom_id(committed)}"
    assert_equal text, committed.said
    assert_no_selector committed_selector
    wait_until("the committed broadcast to be held") { page.evaluate_script("window.heldComposerStreams.length > 0") }
    assert_selector "#messages > [data-pending]", text: text do |bubble|
      bubble.has_text?("Not confirmed yet")
    end
    assert_equal "", find("#composer textarea").value

    # Neither a queued copy nor a different author can prove this send, even
    # if the rendered request ID matches. Simulate those before the real stream.
    page.execute_script(<<~JS, request_id, @agent.user_id.to_s)
      const [requestId, authorId] = arguments
      const fake = (id, author, parent) => {
        const node = document.createElement("article")
        node.id = id
        Object.assign(node.dataset, { requestId, authorId: author, role: "user" })
        document.querySelector(parent).append(node)
      }
      fake("queued-copy", authorId, ".chat__queued")
      fake("other-author", `${authorId}0`, "#messages")
      requestAnimationFrame(() => { document.documentElement.dataset.recoveryControls = "" })
    JS
    assert_selector "html[data-recovery-controls]"
    assert_equal request_id, find("#composer_request_id", visible: :all).value

    page.execute_script("window.releaseComposerStreams()")
    assert_selector committed_selector, text: text
    assert_no_selector "#messages > [data-pending]"
    assert_selector "#composer_request_id:not([value='#{request_id}'])", visible: :all
    recovered_id = find("#composer_request_id", visible: :all).value
    assert_equal "", find("#composer textarea").value

    different = "A different message"
    find("#composer textarea").fill_in(with: different)
    find("#composer button[value=followUp]").click
    second = sent.pop(timeout: Capybara.default_max_wait_time)
    assert second, "Rails dispatched the second send"
    assert_equal [ recovered_id, different ], [ second.fetch("requestId"), words(second.fetch("content")) ]
    assert_selector "#messages > [data-role=user]:not([data-pending])", text: different, count: 1
    assert_selector "#composer_request_id:not([value='#{recovered_id}'])", visible: :all
    assert_no_text Conversation::Submission::Conflict.new.message
    assert_requested submit, times: 2
  end

  # Review, 2026-11-16: with the server down, Send took the message back and put the words in the box, and said
  # nothing, so it looked as if Send did nothing. Chrome offline stands in for a server that can't be reached.
  test "a send that never reaches the server keeps the words and says why" do
    visit conversation_path(@conversation)
    wait_for_live_updates
    page.driver.browser.execute_cdp("Network.enable")
    page.driver.browser.execute_cdp("Network.emulateNetworkConditions", offline: true, latency: 0, downloadThroughput: -1, uploadThroughput: -1)
    find("#composer textarea").fill_in(with: "Are you there?")
    find("#composer textarea").send_keys(:enter)

    assert_selector "#composer_error", text: "Not sent: no connection. Try again."
    assert_selector "#composer textarea" do |box| box.value == "Are you there?" end
    assert_no_selector "#messages > [data-pending]"
  ensure
    page.driver.browser.execute_cdp("Network.emulateNetworkConditions", offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1)
  end

  test "a send refused outside the app keeps the words, offers support, and logs the status" do
    with_setting(:app, :support_address, "help@office.example") do
      visit conversation_path(@conversation)
      wait_for_live_updates
      page.execute_script(<<~JS)
        const form = document.querySelector("#composer")
        form.addEventListener("turbo:before-fetch-request", ({ detail: { fetchOptions } }) => {
          const fetch = window.fetch
          window.fetch = async (resource, options) => {
            if (options?.signal !== fetchOptions.signal) return fetch.call(window, resource, options)
            window.fetch = fetch
            return new Response("Blocked", { status: 403, headers: { "Content-Type": "text/plain" } })
          }
        }, { once: true })
      JS

      find("#composer textarea").fill_in(with: "Are you there?")
      find("#composer textarea").send_keys(:enter)

      assert_selector "#composer_error", text: "Not sent. Try again. If it still fails, write to support."
      assert_selector "#composer_error a[href='mailto:help@office.example']", text: "write to support"
      assert_no_selector "#composer_error", text: "403"
      assert_selector "#composer textarea" do |box| box.value == "Are you there?" end
      assert_no_selector "#messages > [data-pending]"
      assert ActOnSettledPage.console_entries(page).any? { it.message.include?("403") }, "status kept in the log"
    end
  end

  # The page is the window: a flash floats above the composer, never over it,
  # the composer stays on screen, and only the sidebar and the messages scroll.
  test "with a flash showing, a conversation's page fits the window and does not scroll" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    visit conversation_path(@conversation)
    assert_selector ".ui-bubble", text: "Help me choose a drink"
    find("#composer textarea").fill_in(with: "/model gemini")
    find("#composer textarea").send_keys(:enter)
    assert_selector ".flash[data-kind=alert]", text: "No model matches that name."

    assert page.evaluate_script("document.scrollingElement.scrollHeight <= window.innerHeight"), "the document scrolls"
    flash, composer = %w[ .flash #composer ].map { page.evaluate_script("document.querySelector('#{it}').getBoundingClientRect().toJSON()") }
    assert_operator flash["top"], :>=, page.evaluate_script("document.querySelector('.app-header').getBoundingClientRect().bottom"), "the flash is under the header, not behind it"
    assert_operator composer["bottom"], :<=, page.evaluate_script("window.innerHeight"), "the composer is on screen"
    assert_operator flash["bottom"], :<=, composer["top"], "the flash is above the composer, not over it"
  end

  test "a suggestion in an empty conversation is shown sent at once, with the agent working under it" do
    empty = create_conversation(@agent, durable_id: "13")
    stub_request(:get, "#{SIDECAR}/v1/conversations/13").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/13/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return(status: 202, body: { id: 1 }.to_json)
    visit conversation_path(empty)

    click_on "What can you do?"

    assert_no_selector ".chat__empty"
    assert_selector "#messages > [data-pending]", text: "What can you do?"
    assert_selector ".chat__live .ui-typing", text: "Working…", visible: :all
  end

  test "a running command's output shows as it prints, an older frame never overwrites a newer one, and a script's calls keep their order" do
    busy = create_conversation(@agent, durable_id: "15")
    script = { id: "toolu_s", name: "codemode", arguments: { code: "await tools.bash({ command: 'make' })" } }
    stub_request(:get, "#{SIDECAR}/v1/conversations/15").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/15/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "assistant", content: "", toolCalls: [ script, { id: "call_b", name: "bash", arguments: { command: "ls" } } ] } ],
        cursor: 1, more: false }.to_json)
    busy.sync_quietly
    visit conversation_path(busy)
    assert_selector ".ui-trace", text: "Running bash…"

    frame = ->(seq, tools) { busy.receive_frame(seq: seq, busy: true, tail: "", failure: nil, tools: tools) }
    nested = ->(id, output) { { "callId" => "toolu_s/#{id}", "name" => "bash", "status" => "running", "output" => output } }
    frame.(10, [ { "callId" => "call_b", "name" => "bash", "status" => "running", "output" => "first\n" }, nested.("c1", "a"), nested.("c2", "b") ])
    assert_selector "##{Invocation.dom_target('call_b')}_output", text: "first"
    frame.(12, [ nested.("c1", "a and more") ])
    assert_selector ".tool-call__calls .tool-call__output", text: "a and more"
    frame.(11, [ { "callId" => "call_b", "name" => "bash", "status" => "running", "output" => "stale" }, nested.("c1", "stale") ])
    frame.(13, [ { "callId" => "call_b", "name" => "bash", "status" => "running", "output" => "first\nsecond" } ])
    assert_selector "##{Invocation.dom_target('call_b')}_output", text: "second"
    assert_no_text "stale"
    lines = all("##{Invocation.dom_target('toolu_s')}_calls > .tool-call").map { it[:id] }
    assert_equal [ Invocation.dom_target("toolu_s/c1"), Invocation.dom_target("toolu_s/c2") ], lines
  end

  test "a message waiting for the agent shows its state under the reply; Edit takes it back into the box" do
    busy = create_conversation(@agent, durable_id: "16")
    snapshot = stub_request(:get, "#{SIDECAR}/v1/conversations/16").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [], queued: [ { id: "31", mode: "followUp", text: "Rome, not Paris", pictures: 0 } ] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/16/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Book Paris" } ], cursor: 1, more: false }.to_json)
    visit conversation_path(busy)
    wait_for_live_updates
    ConversationSyncJob.perform_now(busy, refresh: true)

    within ".chat__queued" do
      assert_text "Queued · #{@agent} reads this when it finishes"
      assert_text "Rome, not Paris"
      assert_button "Steer instead"
    end

    # A frame says it is a steer now, once the page is listening.
    seq = (Time.current.to_f * 1000).to_i + 1
    busy.receive_frame(seq: seq, busy: true, tail: "", failure: nil, queued: [ { "id" => "31", "mode" => "steer", "text" => "Rome, not Paris", "pictures" => 0 } ])
    assert_selector ".chat__queued", text: "Steering · #{@agent} reads this after its current step"

    # Still waiting when Edit asks, gone when the list is redrawn.
    remove_request_stub(snapshot)
    stub_request(:get, "#{SIDECAR}/v1/conversations/16").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [], queued: [ { id: "31", mode: "steer", text: "Rome, not Paris", pictures: 0 } ] }.to_json).then
      .to_return(body: { status: "running", failure: nil, pendingInputs: [], queued: [] }.to_json)
    withdraw = stub_request(:delete, "#{SIDECAR}/v1/conversations/16/queued/31").with(query: hash_including({})).to_return(body: { withdrawn: true }.to_json)
    within(".chat__queued") { click_on "Edit" }

    assert_no_selector ".chat__queued [data-queued]"
    assert_field "content", with: "Rome, not Paris"
    assert_requested withdraw
  end

  # The queued list's redraw can remove Edit's form before the DELETE answer
  # arrives. Turbo then dispatches turbo:submit-end on document instead of the
  # disconnected form, and echo#recall must still restore the words.
  test "Edit takes the words back into the box when the list is redrawn before its answer" do
    busy = create_conversation(@agent, durable_id: "16")
    stub_request(:get, "#{SIDECAR}/v1/conversations/16").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [], queued: [ { id: "31", mode: "followUp", text: "Rome, not Paris", pictures: 0 } ] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/16/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Book Paris" } ], cursor: 1, more: false }.to_json)
    visit conversation_path(busy)
    wait_for_live_updates
    ConversationSyncJob.perform_now(busy, refresh: true)
    assert_selector ".chat__queued", text: "Rome, not Paris"

    entered = Queue.new
    release = Queue.new
    withdraw = stub_request(:delete, "#{SIDECAR}/v1/conversations/16/queued/31").with(query: hash_including({})).to_return do
      busy.broadcast_queued([])
      entered << true
      release.pop
      { body: { withdrawn: true }.to_json }
    end

    execute_script("document.querySelector('.chat__queued form[data-recall] button').click()")
    assert entered.pop(timeout: 5), "withdraw request never reached the sidecar"
    assert_no_selector ".chat__queued [data-queued]"
    release << true

    assert_field "content", with: "Rome, not Paris"
    assert_requested withdraw
  ensure
    release << true if defined?(release) && release
  end

  test "a page drawn as working hears, once it listens, that the run ended and what waits; an unreachable agent is said" do
    ended = create_conversation(@agent, durable_id: "17")
    ended.update!(status: "running", execution_status: "running")
    stub_request(:get, "#{SIDECAR}/v1/conversations/17").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [], queued: [ { id: "33", mode: "followUp", text: "Make it Lisbon", pictures: 0 } ] }.to_json)
    entries = stub_request(:get, "#{SIDECAR}/v1/conversations/17/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Book Paris" } ], cursor: 1, more: false }.to_json)
    ended.sync!
    visit conversation_path(ended)
    assert_selector ".chat__status[data-status=running]", visible: :all
    assert_selector ".chat__live .ui-typing"

    wait_for_live_updates
    perform_enqueued_jobs(only: ConversationSyncJob)
    assert_selector ".chat__status[data-status=idle]", visible: :all
    assert_no_selector ".chat__live .ui-typing"
    within(".chat__queued") { assert_text "Make it Lisbon" }

    remove_request_stub(entries)
    stub_request(:get, "#{SIDECAR}/v1/conversations/17/entries").with(query: hash_including({})).to_timeout
    ConversationSyncJob.perform_now(ended, refresh: true)
    assert_selector ".flash[role=alert]", text: "The agent couldn’t be reached. Here’s everything saved so far."
    assert_selector ".ui-bubble", text: "Book Paris"
  end

  test "a helper that answered folds its calls into its line, but never hides one that waits for the person" do
    helped = create_conversation(@agent, durable_id: "17")
    helper = { id: "toolu_h", name: "subagent", arguments: { task: "Find the dentist's number." } }
    payload = invocation_payload(helped, tool: "ask_person", arguments: { "question" => "Which dentist?", "options" => %w[ Lee Sam ] }, task_id: 8, call_id: "toolu_h/toolu_q")
    Invocation.receive(helped, task_id: 8, call_id: "toolu_h/toolu_q", tool: "ask_person", arguments: payload[:arguments], digest: payload[:digest])
    stub_request(:get, "#{SIDECAR}/v1/conversations/17").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/17/entries").with(query: hash_including({}))
      .to_return(body: { entries: [
        { id: "1", entryId: 1, role: "assistant", content: "", toolCalls: [ helper ] },
        { id: "2", entryId: 2, role: "toolResult", toolCallId: "toolu_h", toolName: "subagent", content: "It is 555-0100.", callCount: 2,
          calls: [ { callId: "toolu_s", name: "web_search", status: "done", arguments: { query: "dentist near me" }, output: "Two dentists." },
                   { callId: "toolu_q", name: "ask_person", status: "running" } ] }
      ], cursor: 2, more: false }.to_json)
    helped.sync!
    visit conversation_path(helped)

    line = find("##{Invocation.dom_target('toolu_h')}")
    assert line.has_text?("Helper: Find the dentist's number. · 2 calls")
    assert line.has_text?("Which dentist?")
    assert line.has_no_text?("Ran web search")

    line.find("summary", text: "Helper:").click
    assert line.has_text?("Ran web search")
    line.find("summary", text: "Ran web search").click
    assert line.has_text?("dentist near me")
    assert line.has_text?("Two dentists.")
  end

  test "a streaming reply shows whole from frames that carry only what changed, and an older frame never overwrites a newer one" do
    busy = create_conversation(@agent, durable_id: "16")
    stub_request(:get, "#{SIDECAR}/v1/conversations/16").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/16/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Plan Lisbon" } ], cursor: 1, more: false }.to_json)
    busy.sync_quietly
    visit conversation_path(busy)
    frame = ->(seq, tail, sent = nil) { busy.receive_frame(seq: seq, busy: true, tail: tail, thinking: "Hmm", failure: nil, sent: sent && { reply: sent.bytesize, thinking: 3 }) }

    first = "Here's the plan:\n\nFli"
    frame.(10, first)
    assert_selector ".chat__live .ui-bubble", text: "Fli"
    second = "#{first}ghts on the 12th.\n\nShall I"
    frame.(11, second, first)
    third = "#{second} book them?"
    frame.(13, third, second)
    assert_selector ".chat__live .ui-bubble", text: "Shall I book them?"
    page.execute_script(<<~JS)
      window.__lateFrameDone = false
      document.addEventListener("turbo:before-stream-render", event => {
        if (event.target.templateContent?.firstElementChild?.dataset.seq !== "12") return
        requestAnimationFrame(() => { window.__lateFrameDone = true })
      })
    JS
    frame.(12, "#{second} bo", second) # late
    wait_until("the late frame to arrive and settle") { page.evaluate_script("window.__lateFrameDone") }
    blocks = all(".chat__live .ui-bubble .ui-markdown .ui-markdown").map(&:text)
    assert_equal [ "Here's the plan:", "Flights on the 12th.", "Shall I book them?" ], blocks
    assert_selector ".chat__live .ui-reasoning", text: "Thought process", visible: :all
  end

  test "on a narrow screen a long title and the working controls stay on the page, and the box shrinks once sent" do
    busy = create_conversation(@agent, durable_id: "14")
    name_agent(busy.agent, "What time is it for me right now? After checking, write three short paragraphs")
    stub_request(:get, "#{SIDECAR}/v1/conversations/14").with(query: hash_including({}))
      .to_return(body: { status: "running", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/14/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Hello" } ], cursor: 1, more: false }.to_json)
    busy.sync_quietly
    steer = stub_request(:post, "#{SIDECAR}/v1/conversations/14/submissions").with(body: hash_including("whenBusy" => "steer"))
      .to_return(status: 202, body: { id: 2 }.to_json)
    queued = Queue.new
    queue = stub_request(:post, "#{SIDECAR}/v1/conversations/14/submissions").with(body: hash_including("whenBusy" => "followUp"))
      .to_return {
        queued << true
        { status: 202, body: { id: 3 }.to_json }
      }
    page.current_window.resize_to(700, 900)
    visit conversation_path(busy)

    # While it works the header says nothing (a phone's hides the empty line): the composer's Stop says it.
    assert_selector ".chat__status[data-status=running]", text: "", visible: :all
    assert_selector ".composer__stop[aria-label=Stop]"
    assert_no_selector "#stop", visible: :all
    assert_operator page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), :<=, 0

    box = find("#composer textarea")
    one_line = box.evaluate_script("this.offsetHeight")
    box.send_keys("First line", [ :shift, :enter ], "second line", [ :shift, :enter ], "third line")
    # The box grows on input, a frame after the keys: wait for it rather than read it once.
    wait_until { box.evaluate_script("this.offsetHeight") > one_line }
    sent_with = find("#composer input[name=request_id]", visible: false).value
    box.send_keys(:enter)
    assert_selector "#messages > [data-pending]", text: "third line"
    assert_equal one_line, box.evaluate_script("this.offsetHeight")
    # Typing on at once: the server renews only the request id, so nothing typed is lost.
    box.send_keys("And then")
    assert_no_selector "#composer input[name=request_id][value='#{sent_with}']", visible: false
    assert_equal "And then", box.value
    # While the agent works, Enter steered it; Queue waits for it to finish.
    assert_requested steer
    assert_button "Steer"
    box.send_keys(" this")
    click_on "Queue"
    assert_selector "#messages > [data-pending]", text: "And then this"
    take_request(queued, "the follow-up submission to reach the sidecar")
    assert_requested queue
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # Everything the header can hold at once: a long title, a run that stopped
  # with a long reason, a connector that needs the person, and the screen.
  test "a long title, a stopped run's reason and every header button stay apart and on the page, at 1280 and 390 pixels" do
    @agent.user.mcp_servers.create!(name: "notes", url: "https://notes.example.com/mcp", sign_in_needed: true)
    stopped = create_conversation(@agent, durable_id: "15")
    stopped.agent.create_computer!(provider: "sprites", state: "on")
    name_agent(stopped.agent, "What time is it for me right now? After checking, write three short paragraphs about it, then a poem")
    stub_request(:get, "#{SIDECAR}/v1/conversations/15").with(query: hash_including({}))
      .to_return(body: { status: "error", failure: { reason: "rate_limited" }, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/15/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Hello" } ], cursor: 1, more: false }.to_json)
    stopped.sync_quietly
    header = <<~JS
      const parts = { title: ".chat__title", status: ".chat__status", connectors: "#connectors_button", screen: "a[href$='/screen']", new: ".chat__new" };
      const boxes = Object.entries(parts).map(([name, selector]) => [name, document.querySelector(selector)])
        .filter(([, element]) => element && element.getClientRects().length > 0)
        .map(([name, element]) => { const r = element.getBoundingClientRect(); return { name, left: r.left, top: r.top, right: r.right, bottom: r.bottom, clipped: element.scrollWidth > element.clientWidth + 1 }; });
      const apart = (a, b) => a.right <= b.left + 0.5 || b.right <= a.left + 0.5 || a.bottom <= b.top + 0.5 || b.bottom <= a.top + 0.5;
      const overlapping = [];
      boxes.forEach((a, i) => boxes.slice(i + 1).forEach(b => { if (!apart(a, b)) overlapping.push(`${a.name}/${b.name}`); }));
      return { overlapping, names: boxes.map(box => box.name), title: boxes.find(box => box.name === "title"),
               pastTheEdge: boxes.filter(box => box.left < 0 || box.right > window.innerWidth).map(box => box.name),
               statusClipped: boxes.find(box => box.name === "status")?.clipped,
               overflow: document.documentElement.scrollWidth - window.innerWidth };
    JS

    [ [ 1280, 800 ], [ 390, 844 ] ].each do |width, height|
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: height, deviceScaleFactor: 1, mobile: false)
      visit conversation_path(stopped)
      assert_selector ".chat__status", text: "Stopped: the model’s usage limit is reached"
      # A phone folds the buttons into a menu.
      assert_selector ".chat__more"
      measured = page.evaluate_script("(() => { #{header} })()")

      assert_equal [], measured["overlapping"], "overlap at #{width}"
      assert_equal [], measured["pastTheEdge"], "past the edge at #{width}"
      assert_operator measured["overflow"], :<=, 0, "sideways scroll at #{width}"
      assert_not measured["statusClipped"], "status cut off at #{width}"
      assert_operator measured["title"]["right"] - measured["title"]["left"], :>=, 80, "title squeezed at #{width}"
    end
  ensure
    page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
  end

  test "the person attaches a picture, sees it before and after sending, and the agent gets it" do
    png = Base64.strict_decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")
    file = Rails.root.join("tmp/system-test-dot-#{SecureRandom.hex(4)}.png").tap { it.binwrite(png) }
    sent = Queue.new
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      sent << JSON.parse(request.body)
      { status: 202, body: { id: 3 }.to_json }
    }
    visit conversation_path(@conversation)

    find("#composer input[type=file][name='images[]']", visible: false).attach_file(file.to_s)
    assert_selector ".composer__thumb a[target=_blank] img", count: 1
    click_on "Remove #{file.basename}"
    assert_no_selector ".composer__thumb"
    find("#composer input[type=file][name='images[]']", visible: false).attach_file(file.to_s)
    find("#composer textarea").send_keys("What is this?", :enter)

    # Shown at once, picture and words, and the box empties.
    assert_selector "#messages > [data-pending] a.ui-images__link[target=_blank] img[src^='blob:']"
    assert_selector "#messages > [data-pending]", text: "What is this?"
    assert_no_selector ".composer__thumb"
    payload = take_request(sent, "the picture submission to reach the sidecar")
    # With no computer to save it on (Conversation::Handover), the words say so, as a file's do.
    listed = "What is this?\n\n<attached_files>\n#{Conversation::Attachments::HEADING}\n" \
      "- #{file.basename} (image/png, 70 Bytes): not saved: you have no computer here to save it on.\n</attached_files>"
    assert_equal [ { "type" => "text", "text" => listed }, { "type" => "image", "data" => Base64.strict_encode64(png), "mimeType" => "image/png" } ],
      payload["content"].map { it["text"] ? it.merge("text" => words(it["text"])) : it }
  ensure
    file&.delete
  end

  test "the thread dates each day and times the last of each run, in the reader's zone; a tap or hover shows a turn's full date" do
    # Use one instant for the fixtures and the browser's day labels and relative time.
    now = Time.at(evaluate_script("new Date(2026, 10, 20, 12).getTime()") / 1000).utc
    noon = now - 1.day
    still_there_at = now - 2.minutes
    at = ->(time) { (time.to_f * 1000).to_i }
    fixed_clock = page.driver.browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)["identifier"]
      Date = class extends Date {
        constructor(...args) { super(...(args.length ? args : [#{at.(now)}])) }
        static now() { return #{at.(now)} }
      }
    JS
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [
        { id: "1", entryId: 1, role: "user", content: "Morning", at: at.(noon) },
        { id: "2", entryId: 2, role: "assistant", content: "Hello.", at: at.(noon + 2.minutes) },
        { id: "3", entryId: 3, role: "assistant", content: "One more thing.", at: at.(noon + 4.minutes) },
        { id: "4", entryId: 4, role: "user", content: "Still there?", at: at.(still_there_at) },
        { id: "5", entryId: 5, role: "assistant", content: "Yes.", at: at.(now - 1.minute) }
      ], cursor: 5, more: false }.to_json)
    @conversation.resync!
    visit conversation_path(@conversation)

    assert_selector ".ui-markdown", text: "Yes."
    assert_equal [ "Yesterday", "Today" ], all("#messages .ui-time[data-day]", count: 2).map(&:text)
    clock = ->(time) { evaluate_script("new Date(#{at.(time)}).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })") }
    shown = all(".message__time[data-last]").map { it.find("span", match: :first, visible: :all).text(:all) }
    assert_equal [ clock.(noon), clock.(noon + 4.minutes), clock.(still_there_at), "1 min ago" ], shown,
      "Hello. runs on into One more thing., so only the second is timed; the newest says how long ago"

    find(".ui-bubble", text: "Hello.").click # a tap on a phone; a mouse's hover shows the same (layout.css)
    within ".ui-message[data-revealed]" do
      assert_selector ".message__time", text: evaluate_script("new Date(#{at.(noon + 2.minutes)}).toLocaleString(undefined, { dateStyle: 'full', timeStyle: 'short' })")
    end
  ensure
    page.driver.browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: fixed_clock) if fixed_clock
  end

  test "a pasted picture too large to send is made smaller first, and one the browser can't read is refused at once" do
    sent = Queue.new
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      sent << JSON.parse(request.body)
      { status: 202, body: { id: 3 }.to_json }
    }
    visit conversation_path(@conversation)

    # Just over 2,000 pixels of noise: over both limits, and still too large as a PNG at 2,000.
    # Finish encoding the fixture before the alert wait begins, so it only waits for the app.
    page.execute_script(<<~JS)
      const canvas = Object.assign(document.createElement("canvas"), { width: 2001, height: 2001 })
      const context = canvas.getContext("2d"), pixels = context.createImageData(2001, 2001)
      for (let i = 0; i < pixels.data.length; i++) pixels.data[i] = (i % 4 === 3) ? 255 : Math.random() * 255
      context.putImageData(pixels, 0, 0)
      const png = Uint8Array.fromBase64(canvas.toDataURL("image/png").split(",")[1])
      const transfer = new DataTransfer()
      transfer.items.add(new File([ png ], "wide.png", { type: "image/png" }))
      transfer.items.add(new File([ new Uint8Array([ 0, 0, 0, 24, 102, 116, 121, 112 ]) ], "IMG_1.HEIC", { type: "image/heic" }))
      document.querySelector("#composer textarea").dispatchEvent(new ClipboardEvent("paste", { clipboardData: transfer, bubbles: true, cancelable: true }))
    JS
    assert_text "This browser can't open IMG_1.HEIC (HEIC)."
    assert_selector ".composer__thumb", count: 1
    assert_no_selector ".composer__thumb[data-preparing]"
    name, bytes, width, height = evaluate_async_script(<<~JS)
      const file = document.querySelector("#composer input[type=file]").files[0]
      createImageBitmap(file).then(bitmap => arguments[0]([ file.name, file.size, bitmap.width, bitmap.height ]))
    JS
    assert_equal "wide.jpg", name, "too large as a PNG, so a JPEG"
    assert_operator bytes, :<=, Conversation::IMAGE_BYTES
    assert_equal [ 2000, 2000 ], [ width, height ], "no side over 2,000 pixels, the shape kept"

    find("#composer textarea").send_keys("Look", :enter)
    assert_selector "#messages > [data-pending] img"
    payload = take_request(sent, "the image submission to reach the sidecar")
    image = payload["content"].find { it["type"] == "image" }
    assert_equal "image/jpeg", image["mimeType"]
    assert_equal bytes, Base64.decode64(image["data"]).bytesize, "the agent gets the picture as prepared"
  end

  test "New agent from here on a reply opens the form, and starting it lands in the new agent's thread, which begins with the copy" do
    drinks = create_conversation(@agent, durable_id: "16")
    name_agent(drinks.agent, "Drinks")
    history = [ { id: "1", entryId: 1, role: "user", content: "Tea please" }, { id: "2", entryId: 2, role: "assistant", content: "Tea it is." } ]
    { "16" => history + [ { id: "3", entryId: 3, role: "user", content: "Make it green" } ], "50" => history }.each do |id, entries|
      stub_request(:get, "#{SIDECAR}/v1/conversations/#{id}").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/conversations/#{id}/entries").with(query: hash_including({}))
        .to_return(body: { entries: entries, cursor: entries.last[:entryId], more: false }.to_json)
    end
    asked = nil
    fork = stub_request(:post, "#{SIDECAR}/v1/conversations/16/forks").with(body: hash_including(at: 2)) { asked = JSON.parse(it.body) }
      .to_return(status: 201, body: { id: 50 }.to_json)
    drinks.sync!
    visit conversation_path(drinks)

    # A tap on the bubble shows its actions on a touch screen, as the test's browser is.
    reply = find("#messages > [data-role=assistant]", text: "Tea it is.")
    reply.find(".ui-bubble").click
    reply.click_on "New agent from here"

    assert_selector "h1", text: "New agent"
    assert_selector "#agent_from", text: "Starts with a copy of Drinks’s thread"
    fill_in "Name", with: "Tea taster"
    click_on "Start"

    assert_selector ".chat__title", text: "Tea taster"
    taster = @agent.user.agents.find_by!(name: "Tea taster")
    wait_for_live_updates
    ConversationSyncJob.perform_now(taster.conversation, refresh: true)
    assert_selector "#messages .ui-bubble", text: "Tea please"
    assert_no_selector "#messages .ui-bubble", text: "Make it green"
    assert_current_path conversation_path(taster.conversation)
    assert_requested fork
    assert_equal taster.id.to_s, asked.dig("into", "workspaceId")
    assert_equal "50", taster.conversation.durable_id
  end

  test "a conversation with a Sprite has an Open screen link to its screen page; without one, none" do
    visit conversation_path(@conversation)
    assert_selector ".ui-bubble", text: "Help me choose a drink"
    assert_no_link "Open screen"

    @agent.create_computer!(provider: "sprites", state: "on")
    visit conversation_path(@conversation)
    find(".chat__more").click
    assert_link "Open screen", href: conversation_screen_path(@conversation)
    # A wide screen's menu closes as a menu does, with no Cancel row.
    assert_no_button "Cancel"
    menu, more = %w[ #chat_actions .chat__more ].map { page.evaluate_script("document.querySelector(#{it.to_json}).getBoundingClientRect().toJSON()") }
    assert_in_delta more["bottom"] + 4, menu["top"], 2, "a wide screen's menu hangs under its button"
  end

  BOUND = 10

  test "a lost send with no response while online brings the draft back and says Not sent" do
    text, committed = "Please hold the afternoon slot", "#messages > [data-role=user]:not([data-pending])"
    request_id, sent, submit = open_idle_composer_with_abort(after_commit: false)
    send_composer(text)
    assert_selector "html[data-no-response]", wait: BOUND
    assert_selector("#messages > [data-pending]", text: text, wait: BOUND) { it.has_text?("Not confirmed yet") }
    assert_equal [ 0, 1 ], [ @conversation.submissions.where(request_id: request_id).count, evaluate_script("window.__timers.size") ]

    execute_script("window.__flush()")
    assert_no_selector "#messages > [data-pending]", wait: BOUND
    assert_no_text "Not confirmed yet"
    assert_selector "#composer_error", text: "Not sent: no connection. Try again.", wait: BOUND
    assert_equal [ text, request_id ], [ find("#composer textarea").value, find("#composer_request_id", visible: :all).value ]

    find("#composer button[value=followUp]").click
    dispatched = sent.pop(timeout: BOUND)
    flunk "resending draft timed out after #{BOUND}s" if dispatched.nil?
    assert_equal [ request_id, text ], [ dispatched.fetch("requestId"), words(dispatched.fetch("content")) ]
    assert_selector committed, text: text, count: 1, wait: BOUND
    assert_equal "", find("#composer textarea").value
    assert_requested submit, times: 1
  end

  test "a send whose response is lost after commit retires its echo with no refill and no duplicate" do
    text, committed = "Confirming the delivery", "#messages > [data-role=user]:not([data-pending])"
    request_id, sent, submit = open_idle_composer_with_abort(after_commit: true, hold_words: text)
    send_composer(text)
    dispatched = sent.pop(timeout: BOUND)
    flunk "committed send timed out after #{BOUND}s" if dispatched.nil?
    assert_equal request_id, dispatched.fetch("requestId")
    assert_selector "html[data-no-response][data-held-stream]", wait: BOUND
    assert_selector("#messages > [data-pending]", text: text, wait: BOUND) { it.has_text?("Not confirmed yet") }
    assert_equal 1, evaluate_script("window.__timers.size")

    execute_script("window.__release()")
    assert_selector committed, text: text, count: 1, wait: BOUND
    assert_no_selector "#messages > [data-pending]", wait: BOUND
    assert_selector "#composer_request_id:not([value='#{request_id}'])", visible: :all, wait: BOUND
    assert_equal 0, evaluate_script("window.__timers.size")

    execute_script("window.__flush()")
    assert_equal [ "", "" ], [ find("#composer textarea").value, find("#composer_error", visible: :all).text ]
    assert_selector committed, text: text, count: 1
    assert_requested submit, times: 1
  end

  test "reloading before confirmation restores the draft and says Not sent" do
    text, req_id, sent, submit = "Reloaded before confirm", *open_idle_composer_with_abort(after_commit: false)
    send_composer(text)
    assert_unconfirmed(text)
    refresh
    assert_selector "#composer_error", text: "Not sent. Try again.", wait: BOUND
    assert_equal [ text, req_id, nil ], [ find("#composer textarea").value, find("#composer_request_id", visible: :all).value, pending_draft ]
    find("#composer button[value=followUp]").click
    assert_equal [ req_id, text ], sent.pop(timeout: BOUND).then { [ it.fetch("requestId"), words(it.fetch("content")) ] }
    assert_selector COMMITTED, text: text, count: 1, wait: BOUND
    assert_nil pending_draft
    assert_requested submit, times: 1
  end

  test "reloading after a lost-response commit leaves no ghost draft" do
    text, req_id, sent, submit = "Committed before reload", *open_idle_composer_with_abort(after_commit: true, hold_words: "Committed before reload")
    send_composer(text)
    assert_equal req_id, sent.pop(timeout: BOUND)&.fetch("requestId")
    assert_unconfirmed(text)
    refresh
    assert_selector COMMITTED, text: text, count: 1, wait: BOUND
    assert_equal [ "", "", nil ], [ find("#composer textarea").value, find("#composer_error", visible: :all).text, pending_draft ]
    assert_requested submit, times: 1
  end

  private
    COMMITTED = "#messages > [data-role=user]:not([data-pending])"
    def pending_draft = page.evaluate_script("localStorage.getItem('draft:pending:#{@conversation.id}')")
    def assert_unconfirmed(text) = assert_selector("#messages > [data-pending]", text: text, wait: BOUND) { it.has_text?("Not confirmed yet") }
    def send_composer(text)
      find("#composer textarea").fill_in(with: text)
      find("#composer button[value=followUp]").click
    end

    def open_idle_composer_with_abort(after_commit:, hold_words: nil)
      entries, sent = [], Queue.new
      stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(body: { status: "idle", pendingInputs: [] }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return { { body: { entries: entries, cursor: entries.size + 2, more: false }.to_json } }
      submit = stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |req|
        i = JSON.parse(req.body); id = entries.size + 3
        entries += [ { id: id.to_s, entryId: id, role: "user", content: i.fetch("content"), requestId: i.fetch("requestId"), author: i.fetch("author") } ]
        sent << i; { status: 202, body: { id: id, status: "placed" }.to_json }
      }
      @conversation.sync_quietly; visit conversation_path(@conversation); wait_for_live_updates; wait_for_ready_composer
      request_id = find("#composer_request_id", visible: :all).value
      page.execute_script(<<~JS, after_commit, hold_words)
        const [afterCommit, words] = arguments, t = window.__timers = new Map(), set = setTimeout.bind(window), clr = clearTimeout.bind(window)
        window.setTimeout = (fn, ms, ...a) => { const id = set(() => { t.delete(id); fn(...a) }, ms); if (ms === 10000) t.set(id, () => fn(...a)); return id }
        window.clearTimeout = id => { t.delete(id); return clr(id) }
        window.__flush = () => { for (const [ id, run ] of [ ...t ]) { t.delete(id); clr(id); run() } }
        const form = document.querySelector("#composer")
        if (words) {
          const held = [], hold = new AbortController
          addEventListener("turbo:before-stream-render", e => {
            if (e.target.getAttribute("target") !== "messages" || !e.target.templateContent.textContent.includes(words)) return
            e.preventDefault(); held.push(e.target.outerHTML); document.documentElement.dataset.heldStream = ""
          }, { signal: hold.signal })
          window.__release = () => { hold.abort(); held.forEach(s => Turbo.renderStreamMessage(s)) }
        }
        form.addEventListener("turbo:before-fetch-request", ({ detail: { fetchOptions: { signal } } }) => {
          const orig = window.fetch
          window.fetch = async (u, o) => {
            if (o?.signal !== signal) return orig.call(window, u, o)
            window.fetch = orig
            if (afterCommit) { const r = await orig.call(window, u, o); if (r.status !== 200) return r }
            throw new DOMException("aborted", "AbortError")
          }
        }, { once: true })
        form.addEventListener("turbo:submit-end", ({ detail }) => { if (!detail.fetchResponse) document.documentElement.dataset.noResponse = "" }, { once: true })
      JS
      [ request_id, sent, submit ]
    end
end
