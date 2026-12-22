require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The canvas: a document the agent wrote, opened from its card beside the
# thread, edited in one box, looked back through and exported, and the
# person's edits reaching the agent with their next message.
class CanvasTest < ApplicationSystemTestCase
  include AgentTestHelper

  BODY = "# Lisbon\n\n- Day 1: *Alfama*\n- Day 2: Belém\n\n```ruby\nputs \"`tick`\"\n```\n".freeze

  setup do
    install_sidecar_settings
    mock_ajent_auth(name: "Maya")
    visit "/auth/ajent/callback"
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @conversation = create_conversation(@agent)
    write("Trip plan", BODY)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [
      { id: "1", entryId: 1, role: "user", content: "Plan three days in Lisbon" },
      { id: "2", entryId: 2, role: "assistant", content: "[tool: write_document]", toolCalls: [ { id: "call_doc", name: "write_document" } ] },
      { id: "3", entryId: 3, role: "assistant", content: "It's in the canvas." }
    ], cursor: 3, more: false }.to_json)
    @conversation.sync!
    @document = @agent.documents.sole
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the agent's card opens the canvas beside the thread, rendered, and Done closes it" do
    visit conversation_path(@conversation)
    within(".document-card") do
      assert_text "Trip plan"
      assert_text "Wrote · Markdown"
    end
    open_canvas

    assert_selector ".canvas .canvas__title", text: "Trip plan"
    assert_selector ".canvas__page h1", text: "Lisbon"
    assert_selector ".canvas__page em", text: "Alfama"
    assert_selector ".canvas__page pre code", text: "puts"
    assert_no_selector "[data-pane=edit] textarea", visible: true
    chat, canvas = rect(".chat"), rect(".canvas-frame")
    assert_operator canvas["left"], :>=, chat["right"] - 1, "the canvas sits beside the thread"
    assert_operator chat["width"], :>=, 320, "the thread stays readable"
    assert_selector ".chat .ui-bubble", text: "It's in the canvas."
    # Turbo focuses the canvas's autofocus title a repaint after the frame renders, so wait for focus, not read it once.
    assert_selector ".canvas__title:focus", text: "Trip plan"

    click_on "Done"
    assert_no_selector ".canvas"
    assert_selector ".chat .ui-bubble", text: "It's in the canvas."
  end

  test "the person edits and saves, looks back through the history and restores the first version" do
    visit conversation_path(@conversation)
    open_canvas
    choose "Edit", allow_label_click: true
    box = find("[data-pane=edit] textarea")
    assert_equal BODY, box.value
    box.fill_in(with: "# Lisbon\n\n- Day 1: Sintra\n")
    click_on "Save"

    assert_selector ".canvas__page li", text: "Day 1: Sintra"
    assert_selector ".canvas__version", text: /Version 2 · you/
    assert_equal [ 2, "person" ], @document.reload.current_version.then { [ it.number, it.author ] }

    choose "History", allow_label_click: true
    within ".canvas__history" do
      assert_selector "li", count: 2
      assert_selector "li:first-child", text: /Version 2\s*You/
      assert_selector "li:last-child", text: /Version 1\s*#{@agent.name}/
      find("li:last-child").click_on "Restore"
    end

    assert_selector ".canvas__version", text: /Version 3 · you/
    assert_selector ".canvas__page em", text: "Alfama"
    assert_equal BODY, @document.reload.body
  end

  # The canvas's frames load and draw after the click that asks for them has
  # returned: on a loaded CI, History's versions took longer than the next
  # check's wait (CI 10151). So a click waits for the frames it loads
  # (ActOnSettledPage), and these read straight after it.
  test "History returns once the versions are on the page" do
    visit conversation_path(@conversation)
    find(".document-card").click_on "Open"
    # As on a slow server: the versions arrive a second late.
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.fetch = (url, ...rest) => fetch(url, ...rest).then(response =>
        String(url).includes("/versions") ? new Promise(resolve => setTimeout(() => resolve(response), 1000)) : response)
    JS
    choose "History", allow_label_click: true

    assert_selector ".canvas__history li", count: 1, wait: 0
  end

  test "Save returns once the canvas has drawn the saved version" do
    visit conversation_path(@conversation)
    find(".document-card").click_on "Open"
    choose "Edit", allow_label_click: true
    find("[data-pane=edit] textarea").fill_in(with: "# Lisbon\n")
    # As in a starved browser: the saved canvas is drawn a second late.
    page.execute_script(<<~JS)
      addEventListener("turbo:before-frame-render", event => {
        event.preventDefault()
        setTimeout(event.detail.resume, 1000)
      }, { once: true })
    JS
    click_on "Save"

    assert_selector ".canvas__mode-input[data-mode=view]:checked", visible: :all, wait: 0
  end

  test "leaving the box with changes unsaved asks first" do
    visit conversation_path(@conversation)
    open_canvas
    choose "Edit", allow_label_click: true
    find("[data-pane=edit] textarea").send_keys(" and more")

    click_on "Done"
    within("#confirm") { click_on "Cancel" }
    assert_selector ".canvas"
    click_on "Done"
    within("#confirm") { click_on "Leave" }
    assert_no_selector ".canvas"
    assert_equal BODY, @document.reload.body
  end

  test "Copy gives the source exactly, and Download its file" do
    page.driver.browser.execute_cdp("Browser.grantPermissions", origin: page.server_url, permissions: %w[ clipboardReadWrite clipboardSanitizedWrite ])
    visit conversation_path(@conversation)
    open_canvas

    within(".canvas__bar") { click_on "Copy" }
    assert_selector ".canvas__bar", text: "Copied"
    assert_equal BODY, page.evaluate_async_script("navigator.clipboard.readText().then(arguments[0])")
    assert_selector ".canvas__bar a[download='trip-plan.md'][href='#{conversation_document_download_path(@conversation, @document)}']", text: "Download"
  end

  test "a version the agent writes shows in the open canvas as it lands" do
    visit conversation_path(@conversation)
    open_canvas
    assert_selector ".canvas__page h1", text: "Lisbon"

    @document.edit([ { "find" => "# Lisbon", "replace" => "# Porto" } ], by: "agent")

    assert_selector ".canvas__page h1", text: "Porto"
    assert_selector ".canvas__version", text: /Version 2 · Assistant/
  end

  # A version tells the open canvas to fetch its view (the refetch stream action, application.js). One fetch at a
  # time: any that land while one is out ask for exactly one more after it, so the last version shows.
  test "versions that land while the view is being fetched are fetched once more, after it, and the last one shows" do
    visit conversation_path(@conversation)
    open_canvas
    assert_selector ".canvas__page h1", text: "Lisbon"
    page.execute_script(<<~JS)
      window.refetches = []
      window.refetchSignals = 0
      document.addEventListener("turbo:before-stream-render", event => {
        if (event.target.getAttribute("action") !== "refetch") return
        const render = event.detail.render
        event.detail.render = async stream => { await render(stream); window.refetchSignals++ }
      })
      const fetch = window.fetch
      window.fetch = (url, options) => {
        if (options?.headers?.Accept !== "text/vnd.turbo-stream.html") return fetch(url, options)
        return new Promise(resolve => window.refetches.push(() => resolve(fetch(url, options))))
      }
    JS

    @document.edit([ { "find" => "# Lisbon", "replace" => "# Porto" } ], by: "agent")
    wait_until("the first fetch") { page.evaluate_script("window.refetches.length") == 1 }
    @document.edit([ { "find" => "# Porto", "replace" => "# Faro" } ], by: "agent")
    @document.edit([ { "find" => "# Faro", "replace" => "# Braga" } ], by: "agent")
    wait_until("both signals while the first fetch is out") { page.evaluate_script("window.refetchSignals") == 3 }
    assert_equal 1, page.evaluate_script("window.refetches.length"), "no second fetch while one is out"

    page.execute_script("window.refetches[0]()")
    wait_until("the one more") { page.evaluate_script("window.refetches.length") == 2 }
    page.execute_script("window.refetches[1]()")
    assert_selector ".canvas__page h1", text: "Braga"
    assert_selector ".canvas__version", text: /Version 4/
    page.evaluate_async_script("requestAnimationFrame(() => arguments[0](true))")
    assert_equal 2, page.evaluate_script("window.refetches.length"), "two signals during a fetch ask for one more, not two"
  end

  test "a failed refetch logs the error and keeps the current canvas content" do
    visit conversation_path(@conversation)
    open_canvas
    assert_selector ".canvas__page h1", text: "Lisbon"
    page.execute_script(<<~JS)
      window.__refetchErrors = []
      const origError = console.error.bind(console)
      console.error = (...args) => { window.__refetchErrors.push(args.join(" ")); origError(...args) }
      const origFetch = window.fetch.bind(window)
      window.fetch = (input, init) => {
        if (init?.headers?.Accept === "text/vnd.turbo-stream.html") {
          return Promise.resolve(new Response("", { status: 503 }))
        }
        return origFetch(input, init)
      }
    JS

    @document.edit([ { "find" => "# Lisbon", "replace" => "# Porto" } ], by: "agent")
    wait_until("failed refetch error logged") { page.evaluate_script("window.__refetchErrors.length") == 1 }
    assert_includes page.evaluate_script("window.__refetchErrors[0]"), "503"
    assert_selector ".canvas__page h1", text: "Lisbon"
  end

  test "a document saved before the stream connects appears without losing the draft" do
    visit conversation_path(@conversation)
    wait_for_live_updates
    page.execute_script(<<~JS)
      window.threadStream = document.querySelector('turbo-cable-stream-source[channel="WorkspaceStreamsChannel"][data-cursor]')
      window.threadStream.remove()
    JS
    find("#composer textarea").fill_in(with: "Keep this draft")

    write("Packing list", "# Passport", call_id: "call_late")
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [
      { id: "4", entryId: 4, role: "assistant", content: "[tool: write_document]", toolCalls: [ { id: "call_late", name: "write_document" } ] }
    ], cursor: 4, more: false }.to_json)
    ConversationSyncJob.perform_now(@conversation, refresh: true)
    assert_no_selector ".document-card", text: "Packing list", wait: 0

    page.execute_script("document.body.prepend(window.threadStream)")
    find(".document-card", text: "Packing list").click_on "Open"
    assert_selector ".canvas__page h1", text: "Passport"
    assert_field "content", with: "Keep this draft"
  end

  test "the person's edits reach the agent with their next message, as a diff, once" do
    sent = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").with { sent << JSON.parse(it.body)["content"] }.to_return(status: 202, body: { id: 4 }.to_json)
    visit conversation_path(@conversation)
    open_canvas
    choose "Edit", allow_label_click: true
    find("[data-pane=edit] textarea").fill_in(with: BODY.sub("Belém", "Cascais"))
    click_on "Save"
    assert_selector ".canvas__page li", text: "Cascais"

    wait_for_ready_composer
    find("#composer textarea").fill_in(with: "I swapped day two.")
    find("#composer textarea").send_keys(:enter)
    wait_until("the message to reach the sidecar") { sent.any? }

    assert sent.sole.start_with?("I swapped day two.\n\n<document_changes>")
    assert_includes sent.sole, "-- Day 2: Belém\n+- Day 2: Cascais"
    assert_not_includes @agent.documents.changed_since_seen, @document.reload
  end

  test "a web page shows as its highlighted source in a monospaced box, and nothing in it runs" do
    write("Landing page", %(<h1 id="hi">Hi</h1>\n<script>document.title = "ran"</script>\n), kind: "code", language: "html", call_id: "call_page")
    # Its own page: what a phone reloading the canvas, or a browser without JavaScript, shows.
    visit conversation_document_path(@conversation, @agent.documents.find_by!(title: "Landing page"))

    assert_selector ".canvas__kind", text: "HTML code"
    assert_selector ".canvas__page pre code", text: %(<script>document.title = "ran"</script>)
    assert_no_selector ".canvas__page #hi"
    assert_no_selector "iframe"
    assert_not_equal "ran", page.title
    choose "Edit", allow_label_click: true
    assert_match(/mono/i, page.evaluate_script("getComputedStyle(document.querySelector('.canvas__text')).fontFamily"))

    click_on "Done"
    assert_current_path conversation_path(@conversation)
  end

  private
    def write(title, body, kind: "markdown", language: nil, call_id: "call_doc")
      arguments = { "title" => title, "body" => body, "kind" => kind, "language" => language }.compact
      payload = invocation_payload(@conversation, tool: "write_document", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: 7, call_id: call_id, tool: "write_document", arguments: arguments, digest: payload[:digest])
    end

    # Open is a round trip, which took over two seconds on a loaded CI (run 9800). The canvas then loads its own
    # stylesheet and Done's controller (canvas.js). Acting before they arrive, a click can land where the canvas was
    # before its stylesheet moved it, or Done can close it without asking (runs 9265, 9379, 9443). So wait for all three.
    def open_canvas
      find(".document-card").click_on "Open"
      wait_until do
        page.evaluate_script(<<~JS)
          (() => {
            const sheet = document.querySelector(".canvas-frame link[rel=stylesheet]")
            const done = document.querySelector(".canvas .canvas__done")
            return Boolean(sheet?.sheet && done && window.Stimulus?.getControllerForElementAndIdentifier(done, "canvas-done"))
          })()
        JS
      end
    end

    def rect(selector) = page.evaluate_script("document.querySelector('#{selector}').getBoundingClientRect().toJSON()")
end
