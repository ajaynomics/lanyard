require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The agent list beside a thread, kept live over the person's list stream
# (Conversation::Standing, sidebar_order_controller): rows change, move, come
# and go without a reload, and hold still under the person's hand.
class AgentListTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    mock_ajent_auth
    visit "/auth/ajent/callback"
    choose_the_list
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @open = create_conversation(@user.agents.sole)
    @other = create_conversation(@open.agent, durable_id: "21")
    @other.update!(last_message_at: 1.hour.ago, listed_at: 1.hour.ago)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "an agent that needs you moves to the top, a new one appears, an archived one leaves, and the open one stays marked" do
    visit conversation_path(@open)
    assert_equal rows(@open, @other), sidebar

    @other.update!(status: "waiting")
    assert_selector ".chat-sidebar #{rows(@other).first}[data-standing=needs_you]:first-child"
    assert_order rows(@other, @open)

    @open.update!(status: "running")
    assert_selector "#{rows(@open).first}[data-standing=working] a[aria-current=page]"
    @open.update!(current_tool: "bash")
    assert_selector "#{rows(@open).first} a[aria-current=page]", text: "Using bash…"

    assert_equal rows(@other, @open), sidebar, "working moves nothing"

    researcher = @user.start_agent("Researcher").conversation
    assert_selector ".chat-sidebar #{rows(researcher).first}", text: "Researcher"
    assert_order rows(researcher, @other, @open), "the newest news first"

    @other.archive
    assert_no_selector rows(@other).first
  end

  test "a long name shows whole beside a short time" do
    grace = @user.start_agent("Grace Moreno", title: "Research Assistant").conversation
    penelope = @user.start_agent("Penelope Hartwell", title: "Chief of Staff").conversation
    at_midday
    [ [ 1400, 1400, conversation_path(@open) ], [ 1280, 844, conversation_path(@open) ], [ 390, 844, conversations_path ] ].each do |width, height, path|
      page.current_window.resize_to(width, height)
      visit path
      [ grace, penelope ].each do |conversation|
        assert_selector "#{rows(conversation).first} .conversation-row__time", text: /\Anow\z/
        name = "document.querySelector('#{rows(conversation).first} .conversation-row__name')"
        assert evaluate_script("#{name}.scrollWidth <= #{name}.clientWidth"), "#{conversation} shows whole at #{width}px"
      end
      assert_selector "#{rows(@other).first} .conversation-row__time", text: /\A1h\z/
    end
  ensure
    page.current_window.resize_to(1400, 1400)
    at_midday(reset: true)
  end

  test "a long name keeps the room a short time leaves, and only then ends in an ellipsis, at desktop and phone widths" do
    long = @user.start_agent("Bartholomew Featherstonehaugh-Wainwright of the Northern Archive").conversation
    long.update!(last_message_at: 3.days.ago, listed_at: 3.days.ago)
    zone = at_midday
    [ [ 1400, 1400, conversation_path(@open), ".chat-sidebar " ], [ 390, 844, conversations_path, "" ] ].each do |width, height, path, within|
      page.current_window.resize_to(width, height)
      visit path
      row = "#{within}#{rows(long).first}"
      time = find("#{row} .conversation-row__time")
      assert_equal 3.days.ago.in_time_zone(zone).strftime("%a"), time.text
      assert time[:title].present?, "the full time on hover"
      name = "document.querySelector('#{row} .conversation-row__name')"
      assert evaluate_script("#{name}.scrollWidth > #{name}.clientWidth"), "the name ends in an ellipsis at #{width}"
      assert_equal "ellipsis", evaluate_script("getComputedStyle(#{name}).textOverflow")
      widths = all("#{within}.conversation-row__time").map { evaluate_script("arguments[0].getBoundingClientRect().width", it) }.uniq
      assert_equal 1, widths.size, "every row's time is one width at #{width}: #{widths}"
      at = "document.querySelector('#{row} .conversation-row__time')"
      assert evaluate_script("#{at}.scrollWidth <= #{at}.clientWidth"), "the time shows whole at #{width}"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
    at_midday(reset: true)
  end

  test "the sidebar's edge drags its width between a least and a most, keeps it for the next page, and a double-click resets it" do
    visit conversation_path(@open)
    width = -> { evaluate_script("document.querySelector('.chat-sidebar').getBoundingClientRect().width").round }
    default = width.()
    drag = ->(dx) { page.driver.browser.action.move_to(find(".chat-layout__resize").native).click_and_hold.move_by(dx, 0).release.perform }

    drag.(80)
    assert_in_delta default + 80, width.(), 2
    visit conversation_path(@other)
    assert_in_delta default + 80, width.(), 2, "the next page is drawn at it"
    assert_match "--sidebar-width", find(".chat-layout")[:style]

    drag.(600)
    assert_equal 28 * 16, width.(), "no wider than the most"
    drag.(-400)
    assert_equal 14 * 16, width.(), "no narrower than the least"

    edge = find(".chat-layout__resize")
    edge.send_keys(:arrow_right)
    assert_equal 14 * 16 + 16, width.()
    assert_equal (14 * 16 + 16).to_s, edge["aria-valuenow"]

    execute_script("arguments[0].dispatchEvent(new MouseEvent('dblclick', { bubbles: true }))", edge)
    assert_equal default, width.()
    visit conversation_path(@open)
    assert_equal default, width.()
    assert_no_match "--sidebar-width", find(".chat-layout")[:style].to_s
  end

  test "a reply that arrives while its thread is open is read, so the row doesn't turn unread" do
    visit conversation_path(@open)
    assert_selector "#{rows(@open).first} a[aria-current=page]"

    @open.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Booked.")
    assert_selector ".ui-bubble", text: "Booked."
    wait_until("the open thread to be marked read") { !@open.reload.unread? }
    assert_not @open.reload.unread?

    @other.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Here are three options.")
    assert_selector "#{rows(@other).first}[data-standing=unread]", text: "Here are three options."
    assert_order rows(@other, @open), "a reply moves up"
  end

  # Turbo fetches a link ahead under the pointer, and the click then uses that
  # page: Rails never sees the visit, so the page itself says it was opened.
  test "a thread opened by a click after the pointer rested on it is read, and turns unread again only for a new reply" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/21").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/21/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @other.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Here are three options.")
    visit conversation_path(@open)
    assert_selector "turbo-cable-stream-source[data-replied]", visible: :all
    assert_selector "#{rows(@other).first}[data-standing=unread]"

    link = find(".chat-sidebar #{rows(@other).first} a")
    hover_until_prefetched(link, conversation_path(@other))
    link.click
    assert_selector "#{rows(@other).first} a[aria-current=page]"
    wait_until("the opened thread to be marked read") { !@other.reload.unread? }
    assert_not @other.reload.unread?, "opened is read"

    find(".chat-sidebar #{rows(@open).first} a").click
    assert_selector "#{rows(@open).first} a[aria-current=page]"
    assert_selector "#{rows(@other).first}[data-standing=idle]", text: "Here are three options."
    assert_not @other.reload.unread?, "leaving it doesn't make it unread"
    wait_for_live_updates

    execute_script(<<~JS)
      window.__lastCableStream = null
      document.addEventListener("turbo:before-stream-render", event => {
        window.__lastCableStream = event.target?.outerHTML?.slice(0, 400) || null
      })
    JS

    @other.messages.create!(entry_key: "2", entry_id: 2, role: "assistant", content: "One more thing.")
    begin
      assert_selector "#{rows(@other).first}[data-standing=unread]", text: "One more thing."
    rescue Minitest::Assertion => error
      row_data = evaluate_script("Object.assign({}, document.querySelector(#{rows(@other).first.to_json})?.dataset || {})")
      last_cable = evaluate_script("window.__lastCableStream")
      @other.reload
      raise error.class, "#{error.message}\n#1051 context: row=#{row_data.inspect} unread=#{@other.unread?} " \
        "replied_at=#{@other.replied_at&.iso8601(6)} read_at=#{@other.read_at&.iso8601(6)} last_cable=#{last_cable.inspect}", error.backtrace
    end
  end

  # The thread says it was read only once it shows (fetched ahead, as above), after Turbo kept its copy of the
  # list: a back that used that copy would show the row unread.
  test "back from a thread to the phone's list shows its row read, not the list as it was left" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/21").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/21/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @other.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Here are three options.")
    page.current_window.resize_to(390, 844)
    visit conversations_path
    assert_selector "#{rows(@other).first}[data-standing=unread]"

    link = find("#{rows(@other).first} a")
    hover_until_prefetched(link, conversation_path(@other))
    link.click
    assert_current_path conversation_path(@other)
    wait_until("the opened thread to be marked read") { !@other.reload.unread? }
    assert_not @other.reload.unread?

    page.go_back
    assert_current_path conversations_path
    assert_selector "#{rows(@other).first}[data-standing=idle]", text: "Here are three options."
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "a row doesn't move while the pointer is over the list, and does when it leaves" do
    visit conversation_path(@open)
    assert_no_selector "turbo-cable-stream-source:not([connected])", visible: :all
    assert_equal rows(@open, @other), sidebar
    page.execute_script(<<~JS)
      window.__pendingTimers = new Map()
      const realSet = window.setTimeout.bind(window), realClear = window.clearTimeout.bind(window)
      window.setTimeout = (fn, ms, ...args) => {
        const id = realSet(() => { window.__pendingTimers.delete(id); fn(...args) }, ms)
        window.__pendingTimers.set(id, () => fn(...args))
        return id
      }
      window.clearTimeout = id => { window.__pendingTimers.delete(id); return realClear(id) }
      window.__flushTimers = () => {
        for (const [ id, run ] of [ ...window.__pendingTimers ]) {
          window.__pendingTimers.delete(id)
          realClear(id)
          run()
        }
      }
    JS

    find(".chat-sidebar #{rows(@open).first}").hover
    @other.update!(status: "waiting")
    assert_selector "#{rows(@other).first}[data-standing=needs_you]"
    page.execute_script("window.__flushTimers()")
    assert_equal rows(@open, @other), sidebar, "held under the pointer"

    find(".chat-composer, main", match: :first).hover
    page.execute_script("window.__flushTimers()")
    assert_selector ".chat-sidebar #{rows(@other).first}:first-child"
  end

  test "a click that ends on another row than it began on opens nothing" do
    visit conversation_path(@open)
    path = current_path
    prevented = page.evaluate_script(<<~JS, rows(@open).first, rows(@other).first)
      (() => {
        let visited = false
        const onVisit = () => { visited = true }
        document.addEventListener("turbo:before-visit", onVisit, { once: true })
        document.querySelector(`.chat-sidebar ${arguments[0]} a`).dispatchEvent(new PointerEvent("pointerdown", { bubbles: true }))
        const click = new MouseEvent("click", { bubbles: true, cancelable: true })
        document.querySelector(`.chat-sidebar ${arguments[1]} a`).dispatchEvent(click)
        document.removeEventListener("turbo:before-visit", onVisit)
        return click.defaultPrevented && !visited
      })()
    JS
    assert prevented, "cross-row click was not prevented"
    assert_equal path, current_path

    find(".chat-sidebar #{rows(@other).first} a").click
    assert_current_path conversation_path(@other)
  end

  test "a failed read receipt logs the status and keeps the thread unseen until a later attempt succeeds" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/21").with(query: hash_including({})).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/21/entries").with(query: hash_including({})).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @other.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Unread reply.")
    visit conversation_path(@open)
    link = find(".chat-sidebar #{rows(@other).first} a")
    hover_until_prefetched(link, conversation_path(@other))

    execute_script(<<~JS)
      window.__readErrors = []
      const origError = console.error.bind(console)
      console.error = (...args) => { window.__readErrors.push(args.join(" ")); origError(...args) }
      const origFetch = window.fetch.bind(window)
      window.fetch = (input, init) => {
        const url = typeof input === "string" ? input : input?.url
        if (url?.endsWith("/reading")) {
          window.fetch = origFetch
          return Promise.resolve(new Response("", { status: 503 }))
        }
        return origFetch(input, init)
      }
    JS

    link.click
    assert_selector "#{rows(@other).first} a[aria-current=page]"
    wait_until("failed read error logged") { evaluate_script("window.__readErrors.length") == 1 }
    assert_includes evaluate_script("window.__readErrors[0]"), "503"
    assert @other.reload.unread?, "thread stays unread when the server refuses"
    wait_until("reading attempt to settle") do
      evaluate_script("(() => { const c = window.Stimulus.getControllerForElementAndIdentifier(document.getElementById('messages'), 'reading'); return !!c && !c.reading && c.unseen })()")
    end

    execute_script('document.dispatchEvent(new Event("visibilitychange"))')
    wait_until("the retried read receipt to mark the thread read") { !@other.reload.unread? }
    assert_not @other.reload.unread?
  end

  private
    def hover_until_prefetched(link, path)
      execute_script(<<~JS, path)
        window.__prefetched = false
        const target = arguments[0]
        const original = window.fetch
        window.fetch = function(input, init) {
          const url = typeof input === "string" ? input : input?.url
          const headers = input instanceof Request ? input.headers : new Headers(init?.headers)
          const purpose = headers.get("X-Sec-Purpose") || headers.get("Sec-Purpose") || ""
          const pending = original.apply(this, arguments)
          if (purpose.includes("prefetch") && url && new URL(url, location.href).pathname === target) {
            window.fetch = original
            pending.then(response => response.clone().text()).then(() => { window.__prefetched = true })
          }
          return pending
        }
      JS
      link.hover
      wait_until("Turbo to prefetch #{path}") { evaluate_script("window.__prefetched") }
    end

    def rows(*conversations) = conversations.map { "#row_conversation_#{it.id}" }

    # A row's time is drawn by the browser, from its own clock and in its own zone, which Ruby's travel_to
    # can't reach. Put the browser in a zone where it is about midday now, so an hour ago is today and three
    # days ago is one weekday, whatever the hour the suite runs at and the zone the machine is in. Returns
    # the zone; reset: true gives the browser its own again.
    def at_midday(reset: false)
      hours = 12 - Time.now.utc.hour
      zone = reset ? "" : "Etc/GMT#{hours.positive? ? "-" : "+"}#{hours.abs}"
      page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: zone)
      zone
    end

    def sidebar = all(".chat-sidebar .conversation-row").map { "##{it[:id]}" }

    # A move applies a moment after the change, so wait for it.
    def assert_order(expected, message = nil)
      page.document.synchronize { raise Capybara::ExpectationNotMet, message unless sidebar == expected }
    rescue Capybara::ExpectationNotMet
      assert_equal expected, sidebar, message
    end
end
