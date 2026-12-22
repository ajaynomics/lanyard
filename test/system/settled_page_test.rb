require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A key pressed before the controller that answers it has connected is lost
# (ActOnSettledPage): on a loaded CI, ⌘, reached a page whose shortcuts had
# not loaded yet, and Settings never opened.
class SettledPageTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a key press waits for the controller that answers it" do
    visit root_path
    wait_until { page.evaluate_script("!!window.Stimulus?.getControllerForElementAndIdentifier(document.body, 'shortcuts')") }
    # As on a slow load: the shortcuts arrive a second after the page.
    page.execute_script(<<~JS)
      const shortcuts = Stimulus.getControllerForElementAndIdentifier(document.body, "shortcuts").constructor
      Stimulus.unload("shortcuts")
      setTimeout(() => Stimulus.register("shortcuts", shortcuts), 1000)
    JS

    find("body").send_keys([ :control, "," ])
    assert_current_path settings_path
  end

  test "a failed controller import reports the controller name and import error when settling gives up" do
    browser = page.driver.browser
    browser.execute_cdp("Network.enable")
    browser.execute_cdp("Network.setCacheDisabled", cacheDisabled: true)
    browser.execute_cdp("Network.setBlockedURLs", urls: [ "*shortcuts_controller*" ])
    previous_wait = Capybara.default_max_wait_time
    Capybara.default_max_wait_time = 1

    error = assert_raises(Capybara::ExpectationNotMet) { visit root_path }

    assert_includes error.message, "Failed to register controller: shortcuts"
    assert_includes error.message, "Failed to fetch dynamically imported module"
  ensure
    Capybara.default_max_wait_time = previous_wait if previous_wait
    browser&.execute_cdp("Network.setBlockedURLs", urls: [])
    browser&.execute_cdp("Network.setCacheDisabled", cacheDisabled: false)
  end

  # Turbo sends a form by fetch, so the click returned before the answer came,
  # and a loaded CI spent the next check's whole wait on the server (CI 9895,
  # 9908). Read straight after the click, the answer is already on the page.
  test "a click that submits a form returns once its answer is on the page" do
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person signed in
    visit new_agent_skill_path(agent)
    # As on a slow server: every answer arrives half a second late.
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.fetch = (...request) => fetch(...request).then(response => new Promise(resolve => setTimeout(() => resolve(response), 500)))
    JS
    fill_in "Or paste a SKILL.md", with: "---\nname: trip\ndescription: Use when planning a trip.\n---\n\n# Trip\n"
    within("#upload_skill") { click_on "Add" }

    assert_text "Added the trip skill.", wait: 0
  end

  # A confirm dialog's close event comes a task after the button that closes
  # it. Turbo sent the form only then, so the click returned with nothing on
  # its way, and a loaded CI spent the next check's whole wait on the server
  # (CI 10153, Concourse's Disconnect).
  test "a click that answers a confirm returns once the form it sends is answered" do
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person signed in
    agent.skills.create!(name: "trip", description: "Use when planning a trip.", body: "# Trip")
    visit agent_skills_path(agent)
    # As on a loaded browser: the dialog's close event runs half a second late.
    page.execute_script(<<~JS)
      const dialog = document.getElementById("confirm")
      dialog.addEventListener("close", event => {
        event.stopImmediatePropagation()
        setTimeout(() => dialog.dispatchEvent(new Event("close")), 500)
      }, { capture: true, once: true })
    JS
    click_on "Remove"
    within("dialog#confirm[open]") { click_on "Remove" }

    assert_text "Removed the trip skill.", wait: 0
  end

  test "a wait that runs out fails, saying what it waited for" do
    error = assert_raises(Minitest::Assertion) { wait_until("nothing", within: 0.1) { false } }
    assert_equal "waited 0.1 seconds for nothing", error.message
    error = assert_raises(Minitest::Assertion) { wait_until(within: 0.1) { false } }
    assert_match %r{\Awaited 0.1 seconds for the condition at test/system/settled_page_test.rb:\d+\z}, error.message
    error = assert_raises(Minitest::Assertion) { wait_until("the top", within: 0.1, observed: -> { 1141 }) { false } }
    assert_equal "waited 0.1 seconds for the top (last observed: 1141)", error.message
  end

  # Submitting a Turbo Stream form while a refresh visit is in flight cancels
  # the visit via Navigator#stop -> Visit#cancel. Turbo's Visit#cancel leaves
  # html[aria-busy], data-turbo-visit-direction, and the pending progress bar
  # timer behind; because the form answers with a Turbo Stream (no new visit),
  # the page stays busy and the progress bar pops up and stays stuck.
  test "sending a message while a refresh is in flight clears html[aria-busy] and leaves no stuck progress bar" do
    start_hung_refresh_on_conversation
    wait_until("visit progress bar timer to be armed") { page.evaluate_script("Turbo.session.adapter.visitProgressBarTimeout != null") }

    submit_composer_during_refresh("Still here")
    assert_refresh_canceled_cleanly
  end

  # Under CI load, Turbo's 500ms progressBarDelay can elapse before the form
  # submits (or while the POST is in flight), so the bar is already installed
  # when hideVisitProgressBar / hideFormProgressBar calls progressBar.hide().
  # ProgressBar#hide() fades for 450ms (1.5 * animationDuration) before removing
  # .turbo-progress-bar from the DOM.
  test "sending a message after a refresh's progress bar has already shown hides and removes it" do
    start_hung_refresh_on_conversation(progress_bar_delay: 0)
    assert_selector ".turbo-progress-bar", visible: :all

    submit_composer_during_refresh("Still here")
    assert_refresh_canceled_cleanly
  end

  # Navigating away while a pasted picture is still preparing caches the
  # <figure data-preparing aria-busy="true"> thumbnail; Back must not restore
  # a permanently stuck "Preparing…" preview.
  test "leaving a thread while a picture is preparing does not restore a stuck preparing thumbnail on Back" do
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person signed in
    conversation = create_conversation(agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    visit conversation_path(conversation)
    page.execute_script(<<~JS)
      window.createImageBitmap = () => new Promise(() => {})
      const transfer = new DataTransfer()
      transfer.items.add(new File([ new Uint8Array([ 137, 80, 78, 71 ]) ], "slow.png", { type: "image/png" }))
      document.querySelector("#composer textarea").dispatchEvent(new ClipboardEvent("paste", { clipboardData: transfer, bubbles: true, cancelable: true }))
    JS
    assert_selector ".composer__thumb[data-preparing][aria-busy='true']"

    click_on "Settings"
    assert_current_path settings_path
    page.go_back
    assert_current_path conversation_path(conversation)

    assert_no_selector ".composer__thumb[data-preparing]", wait: 1
    assert_no_selector ".composer__thumb[aria-busy]", wait: 1
  end

  # Navigating away while a frame-targeted form (#command_sweep) is in flight
  # must not cache aria-busy / busy on the form or its frame and restore them
  # stuck on Back.
  test "leaving a page while a frame form is submitting does not restore a stuck busy form or frame on Back" do
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person signed in
    conversation = create_conversation(agent)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)

    visit conversation_path(conversation)
    page.execute_script(<<~JS)
      window.__realFetch = window.fetch
      window.fetch = (input, init) => {
        const url = typeof input === "string" ? input : input.url
        if (new URL(url, location.href).pathname.endsWith("/sweep")) {
          return new Promise((_resolve, reject) => {
            init?.signal?.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true })
          })
        }
        return window.__realFetch(input, init)
      }
      document.getElementById("command_sweep").requestSubmit()
    JS
    assert_selector "form#command_sweep[aria-busy='true']", visible: :all
    assert_selector "turbo-frame#conversation_sweep[aria-busy='true'][busy]", visible: :all

    # Navigate away without waiting on the hung /sweep form (as a person clicking Settings would).
    page.execute_script(%(document.querySelector('a[href="#{settings_path}"]').click()))
    assert_current_path settings_path
    page.execute_script("window.fetch = window.__realFetch")
    page.go_back
    assert_current_path conversation_path(conversation)

    assert_no_selector "form#command_sweep[aria-busy]", visible: :all, wait: 1
    assert_no_selector "turbo-frame#conversation_sweep[aria-busy]", visible: :all, wait: 1
    assert_no_selector "turbo-frame#conversation_sweep[busy]", visible: :all, wait: 1
  end

  # A Turbo refresh in flight replaces the DOM when its response renders.
  # Waiting for Turbo idle before finding the target ensures the click hits the
  # live post-refresh element rather than relying on a stale-element retry.
  test "a click while a Turbo refresh replaces the target waits for Turbo idle without retrying a detached node" do
    visit root_path
    page.execute_script(<<~JS)
      const realFetch = window.fetch
      window.fetch = (input, init) => {
        const url = typeof input === "string" ? input : input.url
        const method = (init?.method || (typeof input === "object" && input.method) || "GET").toUpperCase()
        if (method === "GET" && new URL(url, location.href).pathname === location.pathname) {
          window.fetch = realFetch
          return realFetch(input, init).then(response => new Promise(resolve => setTimeout(() => resolve(response), 300)))
        }
        return realFetch(input, init)
      }
      document.addEventListener("turbo:before-render", event => {
        // Force a fresh anchor element so the pre-refresh node is detached even under morph.
        const oldLink = document.querySelector('a[href="#{settings_path}"]')
        if (oldLink) oldLink.replaceWith(oldLink.cloneNode(true))
      }, { once: true })
      Turbo.renderStreamMessage('<turbo-stream action="refresh"></turbo-stream>')
    JS
    assert_selector "html[aria-busy='true']", visible: :all

    link = find("a", text: "Settings")
    assert_not evaluate_script("document.documentElement.hasAttribute('aria-busy')"),
      "find must wait for Turbo idle before returning an element that a refresh is replacing"
    assert evaluate_script("arguments[0].isConnected", link),
      "target element must still be connected after the refresh settles"
    link.click
    assert_current_path settings_path
  end

  test "a prevented turbo:before-stream-render does not leave the page permanently unsettled" do
    visit conversations_path
    assert_selector "a", text: "Settings"

    page.execute_script(<<~JS)
      addEventListener("turbo:before-stream-render", event => event.preventDefault(), { once: true })
      Turbo.renderStreamMessage('<turbo-stream action="append" target="body"><template><p>dropped</p></template></turbo-stream>')
    JS

    find("a", text: "Settings").click
    assert_current_path settings_path
  end

  test "a turbo:reload or full-page navigation during a settled-page wait finishes before unload instead of timing out" do
    visit conversations_path
    assert_selector "a", text: "Settings"

    # The reload fires once the wait holds reloads, so it can't come and go
    # before the wait is listening, however slow the next command is.
    page.execute_script(<<~JS)
      document.documentElement.setAttribute("aria-busy", "true")
      let holding = false
      Object.defineProperty(window, "__settledHoldReload", { configurable: true, get: () => holding, set: held => {
        holding = held
        if (!held) return
        delete window.__settledHoldReload
        window.__settledHoldReload = held
        setTimeout(() => dispatchEvent(new CustomEvent("turbo:reload")))
      } })
    JS

    result = evaluate_async_script(ActOnSettledPage.wait_script(ActOnSettledPage::DRAWN), 1500, true)
    assert_equal [ "__unloading__" ], result,
      "wait_script must release before the browser unloads the document on turbo:reload"

    page.execute_script("document.documentElement.removeAttribute('aria-busy')")
    page.execute_script("Turbo.visit(arguments[0])", turbo_refresh_historical_location_path)
    ActOnSettledPage.wait(page, ActOnSettledPage::DRAWN)
    assert_current_path turbo_refresh_historical_location_path
  end

  test "a Turbo.visit reload firing between DRAWN_FAST and evaluate_async_script hands navigation back without unloading" do
    visit conversations_path
    assert_selector "a", text: "Settings"

    page.execute_script(<<~JS, turbo_refresh_historical_location_path)
      const targetPath = arguments[0]
      window.__realFetch = window.fetch
      window.__turboReloadFired = false
      addEventListener("turbo:reload", () => { window.__turboReloadFired = true }, { once: true })
      window.fetch = (input, init) => {
        const url = input instanceof Request ? input.url : String(input)
        if (new URL(url, location.href).pathname === targetPath) {
          window.fetch = window.__realFetch
          return new Promise(resolve => {
            window.__releaseTurboVisitFetch = () =>
              resolve(new Response("{}", { status: 200, headers: { "Content-Type": "application/json" } }))
          })
        }
        return window.__realFetch(input, init)
      }
      Turbo.visit(targetPath)
    JS

    async_results = []
    driver = page.driver
    original_async = driver.method(:evaluate_async_script)
    released = false
    driver.define_singleton_method(:evaluate_async_script) do |*args, **kwargs, &block|
      unless released
        released = true
        original_async.call(<<~JS)
          const done = arguments[0]
          if (window.__turboReloadFired) return queueMicrotask(() => done(true))
          addEventListener("turbo:reload", () => queueMicrotask(() => done(true)), { once: true })
          window.__releaseTurboVisitFetch?.()
        JS
      end
      original_async.call(*args, **kwargs, &block).tap { |result| async_results << result }
    end
    begin
      ActOnSettledPage.wait(page, ActOnSettledPage::DRAWN)
    ensure
      driver.singleton_class.remove_method(:evaluate_async_script) if driver.singleton_class.method_defined?(:evaluate_async_script)
      page.execute_script("if (window.__realFetch) window.fetch = window.__realFetch")
    end

    assert_equal "__reload__", async_results.dig(0, 0)
    assert_current_path turbo_refresh_historical_location_path
  end

  test "a Turbo.visit tracked_element_mismatch reload during DRAWN wait hands navigation back to WebDriver instead of unloading mid-script" do
    visit conversations_path
    assert_selector "a", text: "Settings"

    page.execute_script(<<~JS, turbo_refresh_historical_location_path)
      const targetPath = arguments[0]
      window.__realFetch = window.fetch
      window.fetch = (input, init) => {
        const url = input instanceof Request ? input.url : String(input)
        if (new URL(url, location.href).pathname === targetPath) {
          window.fetch = window.__realFetch
          return new Promise(resolve => {
            window.__releaseTurboVisitFetch = () => window.__realFetch(input, init).then(resolve)
          })
        }
        return window.__realFetch(input, init)
      }
      Turbo.visit(targetPath)
    JS

    # The page's answer is let go once the DRAWN wait is listening, from inside its own script, not on a 50 ms timer
    # that a slow run lets fire before the wait starts (then the reload comes first and no wait sees it).
    async_results = []
    driver = page.driver
    original_async = driver.method(:evaluate_async_script)
    driver.define_singleton_method(:evaluate_async_script) do |script, *args, **kwargs, &block|
      released = "setTimeout(() => window.__releaseTurboVisitFetch?.())\n#{script}"
      original_async.call(released, *args, **kwargs, &block).tap { |result| async_results << result }
    end
    begin
      ActOnSettledPage.wait(page, ActOnSettledPage::DRAWN)
    ensure
      driver.singleton_class.remove_method(:evaluate_async_script) if driver.singleton_class.method_defined?(:evaluate_async_script)
      page.execute_script("if (window.__realFetch) window.fetch = window.__realFetch")
    end

    assert_equal "__reload__", async_results.dig(0, 0)
    assert_current_path turbo_refresh_historical_location_path
  end

  test "a non-Turbo form submit under the native UA skips async script wait on the departing page" do
    native_ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 Hotwire Native iOS; Turbo Native iOS; bridge-components: []"
    click_button "Sign out"
    assert_current_path "/sign_in"

    with_native_ua = ->(&block) do
      browser = page.driver.browser
      browser.execute_cdp("Network.enable")
      browser.execute_cdp("Network.setBypassServiceWorker", bypass: true)
      browser.execute_cdp("Network.setUserAgentOverride", userAgent: native_ua)
      block.call
    ensure
      browser&.execute_cdp("Network.setUserAgentOverride", userAgent: "")
      browser&.execute_cdp("Network.setBypassServiceWorker", bypass: false)
    end

    with_native_ua.call do
      visit "/sign_in"
      assert_button "Continue with SSO"
      # Even if a lazy frame exists on the departing page, submitting a data-turbo="false"
      # form must never launch evaluate_async_script while the browser is unloading.
      page.execute_script(<<~JS)
        const frame = document.createElement("turbo-frame")
        frame.id = "lazy_departing"
        frame.setAttribute("loading", "lazy")
        frame.setAttribute("src", "/up")
        document.body.appendChild(frame)
      JS

      async_calls = 0
      driver = page.driver
      original_async = driver.method(:evaluate_async_script)
      driver.define_singleton_method(:evaluate_async_script) do |*args, **kwargs, &block|
        async_calls += 1
        original_async.call(*args, **kwargs, &block)
      end
      begin
        click_button "Continue with SSO"
      ensure
        driver.singleton_class.remove_method(:evaluate_async_script)
      end

      assert_equal 0, async_calls,
        "DRAWN must check synchronously first and skip evaluate_async_script when a non-Turbo form is navigating away"
      assert_current_path "/refresh_historical_location"
    end
  end

  test "Selenium UnknownError for a detached node is not rewritten into StaleElementReferenceError" do
    assert_raises(Selenium::WebDriver::Error::UnknownError) do
      Selenium::WebDriver::Remote::Response.new(
        500,
        { "value" => { "error" => "unknown error", "message" => "unknown error: Node with given id does not belong to the document" } }
      )
    end
  end

  test "Chrome console, emulation, and extra-session teardown helpers re-raise WebDriver errors instead of swallowing them" do
    broken_browser = Object.new
    broken_browser.define_singleton_method(:logs) { raise Selenium::WebDriver::Error::WebDriverError, "browser crashed" }
    broken_browser.define_singleton_method(:execute_cdp) { |*| raise Selenium::WebDriver::Error::WebDriverError, "cdp failed" }

    broken_driver = Capybara::Selenium::Driver.allocate
    broken_driver.instance_variable_set(:@browser, broken_browser)
    broken_session = Object.new
    broken_session.define_singleton_method(:driver) { broken_driver }

    assert_raises(Selenium::WebDriver::Error::WebDriverError) { ActOnSettledPage.console_entries(broken_session) }
    assert_raises(Selenium::WebDriver::Error::WebDriverError) { ActOnSettledPage.clear_console(broken_session) }

    instance = self.class.allocate
    instance.instance_variable_set(:@emulation_applied, true)
    instance.instance_variable_set(:@no_browser, nil)
    instance.define_singleton_method(:emulated_device) { { width: 390, height: 844, deviceScaleFactor: 3, mobile: true } }
    instance.define_singleton_method(:emulated_user_agent) { nil }
    original_session = Capybara.method(:current_session)
    Capybara.define_singleton_method(:current_session) { broken_session }
    begin
      assert_raises(Selenium::WebDriver::Error::WebDriverError) { instance.clear_device_emulation }
    ensure
      Capybara.define_singleton_method(:current_session, original_session)
    end

    quits = 0
    hung_extra = Object.new
    hung_extra.define_singleton_method(:quit) do
      quits += 1
      raise Net::ReadTimeout, "extra session hung" if quits == 1
    end
    pool = Capybara.send(:session_pool)
    pool["synthetic_hung_extra"] = hung_extra
    assert_raises(Net::ReadTimeout) { send(:quit_extra_sessions) }
    assert_equal 2, quits, "extra session is still dropped on the second quit before re-raising"
  ensure
    Capybara.send(:session_pool).delete("synthetic_hung_extra")
  end

  private
    def start_hung_refresh_on_conversation(progress_bar_delay: nil)
      agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person signed in
      conversation = create_conversation(agent)
      entries = []
      stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
        .to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
        .to_return { { body: { entries: entries, cursor: entries.size.nonzero?, more: false }.to_json } }
      stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
        sent = JSON.parse(request.body)
        entries = [ { id: "1", entryId: 1, role: "user", content: sent["content"], requestId: sent["requestId"], author: { userId: agent.user_id.to_s } } ]
        { status: 202, body: { id: 3 }.to_json }
      }

      visit conversation_path(conversation)
      page.execute_script(<<~JS, progress_bar_delay)
        if (arguments[0] != null) Turbo.session.progressBarDelay = arguments[0]
        const realFetch = window.fetch
        window.fetch = (input, init) => {
          const url = typeof input === "string" ? input : input.url
          const method = (init?.method || (typeof input === "object" && input.method) || "GET").toUpperCase()
          if (method === "GET" && new URL(url, location.href).pathname === location.pathname) {
            return new Promise((_resolve, reject) => {
              init?.signal?.addEventListener("abort", () => reject(new DOMException("Aborted", "AbortError")), { once: true })
            })
          }
          return realFetch(input, init)
        }
        Turbo.renderStreamMessage('<turbo-stream action="refresh"></turbo-stream>')
      JS
      assert_selector "html[aria-busy='true']", visible: :all
    end

    def submit_composer_during_refresh(text)
      page.execute_script(<<~JS, text)
        const textarea = document.querySelector("#composer textarea")
        textarea.value = arguments[0]
        textarea.dispatchEvent(new Event("input", { bubbles: true }))
        document.getElementById("composer").requestSubmit()
      JS
      assert_selector "#messages > [data-role=user]:not([data-pending]) .ui-bubble__text", text: text
      # requestSubmit bypassed ActOnSettledPage's click wrapper, and ActionCable
      # can append the bubble before POST finishes formSubmissionFinished.
      ActOnSettledPage.wait(page, ActOnSettledPage::ANSWERED)
    end

    def assert_refresh_canceled_cleanly
      assert_no_selector "html[aria-busy]", visible: :all, wait: 0
      assert_no_selector "html[data-turbo-visit-direction]", visible: :all, wait: 0
      assert_nil page.evaluate_script("Turbo.session.adapter.visitProgressBarTimeout"), "canceled visit must clear its pending progress bar timer"
      assert_nil page.evaluate_script("Turbo.session.adapter.formProgressBarTimeout"), "finished form must clear its pending progress bar timer"
      bar = page.evaluate_script("({ visible: Turbo.session.adapter.progressBar.visible, hiding: Turbo.session.adapter.progressBar.hiding })")
      assert !bar["visible"] || bar["hiding"], "canceled visit left the progress bar stuck visible: #{bar.inspect}"
      wait_until("hiding progress bar to uninstall") { !page.evaluate_script("Turbo.session.adapter.progressBar.hiding") }
      assert_no_selector ".turbo-progress-bar", visible: :all, wait: 0
      # A normal click must work without hitting a stuck html[aria-busy].
      find("#composer textarea").click
    end
end
