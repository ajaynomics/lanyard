require "test_helper"
require_relative "test_helpers/chrome_shared_memory"
require_relative "test_helpers/browser_ajent"
require_relative "test_helpers/explains_unconnected_stream_sources"
require_relative "test_helpers/chromedriver_unanswered"
require_relative "test_helpers/browser_gone"
require_relative "test_helpers/wedged_reset"

# Capybara's default server is Puma. This app is Falcon, so the browser tests
# drive the server production runs.
Capybara.register_server :falcon do |app, port, host|
  require "rackup/handler/falcon"
  Rackup::Handler::Falcon.run(app, Host: host, Port: port)
end
Capybara.server = :falcon

# Capybara's own two seconds ran out on a CI host loaded near 40, on pages
# that were slow, not wrong. A check that should fail still fails, only later;
# one that must not wait says so with its own wait:.
Capybara.default_max_wait_time = 10

# This machine's Chromium is /usr/bin/chromium; CI's comes from setup-chrome,
# which says where it put Chrome and its driver (CHROME_BIN, CHROMEDRIVER_PATH).
# Naming the driver stops Selenium Manager reaching for the network to find one;
# if neither the override nor the known paths are executable, fail loudly.
module SystemBrowserExecutable
  CHROMEDRIVER = %w[ /usr/bin/chromedriver /usr/local/bin/chromedriver ].freeze
  CHROME = %w[ /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome /usr/bin/google-chrome-stable ].freeze

  def self.find!(env_key, fallbacks)
    candidates = ENV[env_key].to_s.empty? ? fallbacks : [ ENV[env_key] ]
    candidates.find { |path| File.executable?(path) } or
      raise "No executable found for #{env_key}; tried: #{candidates.join(", ")}"
  end
end

Selenium::WebDriver::Chrome::Service.driver_path = SystemBrowserExecutable.find!("CHROMEDRIVER_PATH", SystemBrowserExecutable::CHROMEDRIVER)

# Capybara's evaluate_async_script sets the browser's script timeout to its
# own short wait and never puts it back. The browser lives across tests, so
# every later script had two seconds rather than thirty (CI run 10181).
module RestoresScriptTimeout
  def evaluate_async_script(...)
    timeouts = browser.manage.timeouts
    before = timeouts.script
    super
  ensure
    timeouts.script = before if before
  end
end
Capybara::Selenium::Driver.prepend(RestoresScriptTimeout)

require "turbo/system_test_helper"
Turbo::SystemTestHelper.prepend(ExplainsUnconnectedStreamSources)

# Turbo can show the next page before it lets that page take clicks: while
# <html aria-busy> stands, Chrome hands a click to the page being replaced
# (CI 9457, 9458). And each Stimulus controller arrives by its own import
# (eagerLoadControllersFrom), so a page can take a key press, a click or typing
# before the controller that answers it has connected, and it is lost: ⌘, went
# to a page with no shortcuts yet. Every action waits for both, checked on the
# whole document so one inside `within` waits too.
#
# Only identifiers the import map provides as controllers/*_controller are
# awaited: the rest come with a module of their own (settings.js, native.js)
# or never in this browser, and waiting for them could hang.
#
# A browser's own form submission holds the click until the server answers
# and the next page loads, as a visit does. Turbo sends the form by fetch, so
# the click returned at once, and the next check spent its own wait on the
# server: on a loaded CI it ran out first (CI 9895, 9908). So an action then
# waits, as a visit does, for the answer (no form[aria-busy], none still
# being read), and then for the visit that draws it (html[aria-busy]). Turbo
# ends a submission (turbo:submit-end) before it reads the answer and starts
# that visit, so answers being read are counted from the first check on a
# page, before any action there.
#
# A turbo-frame loads and draws on its own, and no html[aria-busy] covers it:
# Turbo clears the frame's aria-busy before reading the answer, then draws it
# at a later repaint, and a lazy frame starts only when the browser's
# intersection check finds it shown. Choosing History returned while its
# versions loaded, and the next check spent its wait on them (CI 10151). So
# the drawn check lets that intersection check run, for any lazy frame to
# start, and then waits for every frame loading or drawing.
module ActOnSettledPage
  # What holds a page, as a failure names it: each element by tag and id, and
  # the address it waits on (a form's action, a frame's src).
  HELD = <<~'JS'
    const held = element => {
      const [ name, address ] = element.localName == "form" ? [ "action", element.getAttribute("action") ] : [ "src", element.getAttribute("src") ]
      return `${element.localName}${element.id ? `#${element.id}` : ""}${address ? ` (${name} ${address})` : ""}`
    }
    const busy = () => [ ...document.querySelectorAll("[aria-busy]:not(html)") ].map(held)
  JS

  # Installs idempotent listeners on the page so event-driven waits wake on the
  # exact Turbo/Stimulus/DOM transitions without Ruby polling or stale retries.
  TRACKERS = <<~'JS'
    const notifySettled = () => dispatchEvent(new Event("settled-page:check"))
    const hookStimulus = app => {
      if (!app || app.__settledHooked) return
      app.__settledHooked = true
      const register = app.register.bind(app)
      app.register = (...args) => {
        const result = register(...args)
        queueMicrotask(notifySettled)
        return result
      }
    }
    if (window.Stimulus) hookStimulus(window.Stimulus)
    else if (!Object.getOwnPropertyDescriptor(window, "Stimulus")?.set) {
      let currentStimulus
      Object.defineProperty(window, "Stimulus", {
        configurable: true,
        get() { return currentStimulus },
        set(app) {
          currentStimulus = app
          hookStimulus(app)
          queueMicrotask(notifySettled)
        }
      })
    }
    window.formAnswersBeingRead ??= (() => {
      const reading = new Set
      addEventListener("turbo:submit-end", ({ detail: { fetchResponse } }) => {
        const html = fetchResponse?.responseHTML
        if (!html) return
        reading.add(html)
        html.finally(() => setTimeout(() => { reading.delete(html); notifySettled() }, 0))
      })
      return reading
    })()
    window.framesInFlight ??= (() => {
      const frames = { loading: new Set, drawing: new Set }
      addEventListener("turbo:before-fetch-request", ({ target }) => target.localName == "turbo-frame" && frames.loading.add(target))
      addEventListener("turbo:before-frame-render", ({ target }) => frames.drawing.add(target))
      addEventListener("turbo:frame-render", ({ target }) => { frames.drawing.delete(target); notifySettled() })
      addEventListener("turbo:frame-load", () => notifySettled())
      return frames
    })()
    window.nativeNavigationInFlight ??= (() => {
      let navigating = false
      window.__markNativeNavigation = () => { navigating = true }
      addEventListener("submit", event => {
        const form = event.target
        const method = (event.submitter?.getAttribute("formmethod") || form?.getAttribute?.("method") || "").toLowerCase()
        const target = event.submitter?.getAttribute("formtarget") || form?.getAttribute?.("target")
        if (method === "dialog" || (target && target !== "_self")) return
        queueMicrotask(() => { if (!event.defaultPrevented) navigating = true })
      })
      addEventListener("beforeunload", () => { navigating = true })
      addEventListener("pagehide", () => { navigating = true })
      return () => navigating
    })()
    const hookTurbo = turbo => {
      const adapter = turbo?.session?.adapter
      if (!adapter || adapter.__settledReloadHooked) return
      adapter.__settledReloadHooked = true
      const originalReload = adapter.reload.bind(adapter)
      adapter.reload = function(reason) {
        const target = (this.redirectedToLocation || this.location)?.toString() || window.location.href
        if (window.__settledHoldReload) {
          window.__pendingTurboReload = target
          document.documentElement.dispatchEvent(new CustomEvent("turbo:reload", { bubbles: true, composed: true, detail: reason }))
          return
        }
        window.__markNativeNavigation?.()
        return originalReload(reason)
      }
    }
    if (window.Turbo) hookTurbo(window.Turbo)
    else if (!Object.getOwnPropertyDescriptor(window, "Turbo")?.set) {
      let currentTurbo
      Object.defineProperty(window, "Turbo", {
        configurable: true,
        get() { return currentTurbo },
        set(turbo) {
          currentTurbo = turbo
          hookTurbo(turbo)
        }
      })
    }
    window.turboRendersInFlight ??= (() => {
      const renders = new Set
      const track = promise => {
        if (!promise || renders.has(promise)) return
        renders.add(promise)
        promise.finally(() => { renders.delete(promise); notifySettled() })
      }
      addEventListener("turbo:before-render", event => {
        const viewRender = window.Turbo?.session?.view?.renderPromise
        queueMicrotask(() => {
          if (event.defaultPrevented) return
          track(viewRender)
        })
      })
      addEventListener("turbo:before-stream-render", event => {
        const stream = event.target
        queueMicrotask(() => {
          if (event.defaultPrevented) return
          track(stream?.renderPromise)
        })
      })
      return () => renders.size
    })()
  JS

  UNSETTLED = <<~'JS'.sub("/* HELD */", HELD).sub("/* TRACKERS */", TRACKERS)
    (() => {
      /* HELD */
      /* TRACKERS */
      if (window.nativeNavigationInFlight?.()) return []
      if (document.readyState !== "complete") return [ `document.readyState=${document.readyState}` ]
      if (document.documentElement.hasAttribute("aria-busy")) return [ "html[aria-busy]", ...busy() ]
      if (window.turboRendersInFlight?.() > 0) return [ "turbo render" ]
      const importmap = document.querySelector("script[type=importmap]")
      if (!importmap) return []
      if (!window.Stimulus) return [ "Stimulus" ]
      const provided = Object.keys(JSON.parse(importmap.text).imports)
        .map(path => path.match(/^controllers\/(.+)_controller$/)?.[1]).filter(Boolean)
        .map(name => name.replace(/\//g, "--").replace(/_/g, "-"))
      return [ ...document.querySelectorAll("[data-controller]") ].flatMap(element =>
        element.getAttribute("data-controller").split(/\s+/)
          .filter(identifier => provided.includes(identifier) && !Stimulus.getControllerForElementAndIdentifier(element, identifier)))
    })()
  JS

  ANSWERED = <<~'JS'.sub("/* HELD */", HELD).sub("/* TRACKERS */", TRACKERS)
    (() => {
      /* HELD */
      /* TRACKERS */
      if (window.nativeNavigationInFlight?.()) return []
      const forms = [ ...document.querySelectorAll("form[aria-busy]") ].map(held)
      if (forms.length) return forms
      if (window.formAnswersBeingRead?.size) return [ "a form's answer" ]
      return []
    })()
  JS

  DRAWN = <<~'JS'.sub("/* HELD */", HELD).sub("/* TRACKERS */", TRACKERS)
    (() => {
      /* HELD */
      /* TRACKERS */
      if (window.nativeNavigationInFlight?.()) return []
      const { drawing = [], loading = [] } = window.framesInFlight ?? {}
      const frames = [ ...drawing, ...[ ...loading ].filter(frame => frame.matches("[src]:not([complete])")) ]
      return [
        ...document.documentElement.hasAttribute("aria-busy") ? [ "html[aria-busy]", ...busy() ] : [],
        ...window.turboRendersInFlight?.() > 0 ? [ "turbo render" ] : [],
        ...frames.filter(frame => frame.isConnected).map(held)
      ]
    })()
  JS

  DRAWN_FAST = <<~'JS'.sub("/* HELD */", HELD).sub("/* TRACKERS */", TRACKERS)
    (() => {
      /* HELD */
      /* TRACKERS */
      if (window.nativeNavigationInFlight?.()) return []
      const { drawing = [], loading = [] } = window.framesInFlight ?? {}
      const frames = [ ...drawing, ...[ ...loading ].filter(frame => frame.matches("[src]:not([complete])")) ]
      const unsettled = [
        ...document.documentElement.hasAttribute("aria-busy") ? [ "html[aria-busy]", ...busy() ] : [],
        ...window.turboRendersInFlight?.() > 0 ? [ "turbo render" ] : [],
        ...frames.filter(frame => frame.isConnected).map(held)
      ]
      if (unsettled.length) return unsettled
      if (document.querySelector("turbo-frame[loading=lazy][src]:not([complete])")) return [ "lazy turbo-frame" ]
      return []
    })()
  JS

  def self.fast_check_script(check_expression)
    <<~JS
      ((armReloadHold) => {
        if (window.__pendingTurboReload) {
          const target = window.__pendingTurboReload
          window.__pendingTurboReload = null
          window.__settledHoldReload = false
          return [ "__reload__", target ]
        }
        const unsettled = (#{check_expression})
        if (window.__pendingTurboReload) {
          const target = window.__pendingTurboReload
          window.__pendingTurboReload = null
          window.__settledHoldReload = false
          return [ "__reload__", target ]
        }
        if (unsettled.length && armReloadHold) window.__settledHoldReload = true
        return unsettled
      })(arguments[0])
    JS
  end

  # Waits on real browser events (MutationObserver, Turbo lifecycle events,
  # Stimulus.register hook, IntersectionObserver for lazy frames) until the
  # check returns empty or the deadline expires, with no Ruby sleep/retry loop.
  def self.wait_script(check_expression)
    <<~JS
      const [ timeoutMs, inspectLazy, done ] = arguments
      const checkNow = () => (#{check_expression})
      const consumePendingReload = () => {
        if (!window.__pendingTurboReload) return null
        const target = window.__pendingTurboReload
        window.__pendingTurboReload = null
        return [ "__reload__", target ]
      }
      let finished = false
      let timer = null
      let observer = null
      let lazyObserver = null
      const events = [ "settled-page:check", "load", "turbo:load", "turbo:render", "turbo:morph", "turbo:submit-end", "turbo:frame-render", "turbo:frame-load" ]
      const unloadEvents = [ "beforeunload", "pagehide" ]
      const finish = result => {
        if (finished) return
        finished = true
        window.__settledHoldReload = false
        if (timer) clearTimeout(timer)
        observer?.disconnect()
        lazyObserver?.disconnect()
        events.forEach(name => { window.removeEventListener(name, onEvent); document.removeEventListener(name, onEvent) })
        window.removeEventListener("turbo:reload", onReload)
        document.removeEventListener("turbo:reload", onReload)
        unloadEvents.forEach(name => window.removeEventListener(name, onUnload))
        done(result)
      }
      const evaluate = () => {
        if (finished) return
        const pendingReload = consumePendingReload()
        if (pendingReload) return finish(pendingReload)
        const left = checkNow()
        if (!left.length) finish([])
      }
      const onEvent = () => {
        queueMicrotask(evaluate)
        requestAnimationFrame(evaluate)
      }
      const onReload = () => finish(consumePendingReload() || [ "__unloading__" ])
      const onUnload = () => finish([ "__unloading__" ])
      const attachUnloadListeners = () => {
        window.__settledHoldReload = true
        window.addEventListener("turbo:reload", onReload)
        document.addEventListener("turbo:reload", onReload)
        unloadEvents.forEach(name => window.addEventListener(name, onUnload))
      }
      const startWaiting = () => {
        if (finished) return
        const pendingReload = consumePendingReload()
        if (pendingReload) return finish(pendingReload)
        const initial = checkNow()
        if (!initial.length) return finish([])
        if (document.documentElement) {
          observer = new MutationObserver(onEvent)
          observer.observe(document.documentElement, { subtree: true, childList: true, attributes: true, attributeFilter: [ "aria-busy", "complete", "src", "data-controller" ] })
        }
        events.forEach(name => { window.addEventListener(name, onEvent); document.addEventListener(name, onEvent) })
        if (timer) clearTimeout(timer)
        timer = setTimeout(() => finish(consumePendingReload() || checkNow()), timeoutMs)
        evaluate()
      }
      attachUnloadListeners()
      const pendingReload = consumePendingReload()
      if (pendingReload) return finish(pendingReload)
      if (inspectLazy) {
        const lazy = document.querySelectorAll("turbo-frame[loading=lazy][src]:not([complete])")
        if (lazy.length) {
          lazyObserver = new IntersectionObserver(() => {
            lazyObserver?.disconnect()
            lazyObserver = null
            setTimeout(startWaiting, 0)
          })
          lazy.forEach(frame => lazyObserver.observe(frame))
          timer = setTimeout(() => finish(consumePendingReload() || checkNow()), timeoutMs)
          return
        }
      }
      startWaiting()
    JS
  end

  # Chrome's browser log drains on read. Buffer entries on the session so
  # give-up messages can include SEVERE console errors without emptying the
  # .console.log written by save_failure_evidence.
  def self.console_entries(session)
    return [] unless session.driver.is_a?(Capybara::Selenium::Driver)
    entries = session.instance_variable_get(:@buffered_console_entries) || []
    entries.concat(session.driver.browser.logs.get(:browser))
    session.instance_variable_set(:@buffered_console_entries, entries)
  end

  def self.clear_console(session)
    return unless session.driver.is_a?(Capybara::Selenium::Driver)
    session.instance_variable_set(:@buffered_console_entries, [])
    session.driver.browser.logs.get(:browser)
  end

  def self.wait(session, script = UNSETTLED, unloads_left: 2)
    return unless session.driver.is_a?(Capybara::Selenium::Driver)

    wait_seconds = Capybara.default_max_wait_time
    fast_script = script == DRAWN ? DRAWN_FAST : script
    unsettled = session.evaluate_script(fast_check_script(fast_script), wait_seconds > 0)
    return if unsettled.empty?
    if unsettled.first == "__reload__" && unloads_left > 0
      session.driver.visit(unsettled.last)
      return wait(session, script, unloads_left: unloads_left - 1)
    end

    if wait_seconds > 0
      timeout_ms = [ (wait_seconds * 1000).to_i - 50, 50 ].max
      # Keep WebDriver's script timeout strictly above our JS deadline so the
      # browser timer returns the unsettled elements cleanly without raising
      # ScriptTimeoutError.
      unsettled = Capybara.using_wait_time(wait_seconds + 2) do
        session.evaluate_async_script(wait_script(script), timeout_ms, script == DRAWN)
      end
    end
    return if unsettled.empty?
    if unsettled.first == "__reload__" && unloads_left > 0
      session.driver.visit(unsettled.last)
      return wait(session, script, unloads_left: unloads_left - 1)
    end
    return wait(session, script, unloads_left: unloads_left - 1) if unsettled == [ "__unloading__" ] && unloads_left > 0

    errors = console_entries(session).select { it.level == "SEVERE" }.map(&:message).uniq
    detail = errors.any? ? "\nBrowser console errors:\n#{errors.map { "  #{it}" }.join("\n")}" : ""
    raise Capybara::ExpectationNotMet, "The page is not settled: #{unsettled.uniq.join(", ")}#{detail}"
  end

  %i[ click send_keys set select_option ].each do |action|
    define_method(action) do |*args, **options, &block|
      ActOnSettledPage.wait(session)
      super(*args, **options, &block).tap do
        ActOnSettledPage.wait(session, ANSWERED)
        ActOnSettledPage.wait(session, DRAWN)
      end
    end
  end
end
Capybara::Node::Element.prepend(ActOnSettledPage)

# Wait for Turbo idle before locating an element so a refresh or morph in flight
# settles before find returns a DOM node, rather than clicking a detached node.
module FindOnSettledPage
  def find(*args, **options, &optional_filter_block)
    ActOnSettledPage.wait(session)
    super
  end
end
Capybara::Node::Finders.prepend(FindOnSettledPage)

# The browser's own navigations act too: a back taken while the last visit
# still draws is taken from that visit (CI 9733). And each returns at the load
# event, before the controllers connect, so a rect or script read straight
# after reads a page still changing (CI 9877). So each waits after, and each
# but a visit, which may leave a page mid-request on purpose, waits before.
#
# Under heavy CI load, ChromeDriver's POST /url on a fresh session (data:,) or
# a reset session (about:blank) can return before Chrome commits the navigation
# Blank pages have readyState=complete and no
# importmap, so ActOnSettledPage.wait returned immediately on the blank page.
# Wait for the browser to leave the blank placeholder before settling.
module NavigateSettledPage
  BLANK_URL = /\A(?:|about:blank|data:,)\z/i
  BLANK_TARGET = /\A(?:about:blank|data:)/i

  %i[ visit refresh go_back go_forward ].each do |navigation|
    define_method(navigation) do |*args, **options, &block|
      ActOnSettledPage.wait(self) unless navigation == :visit
      super(*args, **options, &block).tap do
        wait_for_navigation_from_blank(args.first) if navigation == :visit
        ActOnSettledPage.wait(self)
      end
    end
  end

  private
    def wait_for_navigation_from_blank(visit_uri)
      return unless driver.is_a?(Capybara::Selenium::Driver)
      return if visit_uri.to_s.match?(BLANK_TARGET)

      assert_no_current_path(BLANK_URL, url: true)
    end
end
Capybara::Session.prepend(NavigateSettledPage)

# Capybara clears a reused browser's session but leaves its window size behind.
# Remember only windows a test resizes, including those with a phone default.
module RestoreResizedBrowserWindows
  def resize_window_to(handle, width, height)
    (@original_window_sizes ||= {})[handle] ||= window_size(handle)
    super
  end

  def restore_resized_windows
    return unless @original_window_sizes

    window_handles.each do |handle|
      size = @original_window_sizes[handle]
      resize_window_to(handle, *size) if size && window_size(handle) != size
    end
  ensure
    @original_window_sizes = nil
  end
end
Capybara::Selenium::Driver.prepend(RestoreResizedBrowserWindows)

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  parallelize(workers: :number_of_processors)

  # chromedriver makes each browser a fresh profile in TMPDIR and removes it at
  # quit. A form's POST goes through that profile's HTTP cache before it is sent,
  # and in CI /tmp is on the disk the jobs contend for: a stall there held forms
  # busy past every wait, and a new browser's first page past Selenium's 30
  # seconds (CI 10253, 10256, 10265). With room in /dev/shm the profiles, and
  # these tests' other scratch files, are kept there instead. Every worker's
  # Chrome shares it, so it needs room for all of them. Only while a system
  # test runs: /dev/shm is often noexec, and a test beside them in the same
  # process may run a script it writes to a temporary folder.
  WORKERS = Minitest.parallel_executor.size
  SCRATCH = ("/dev/shm" if ChromeSharedMemory.room?(workers: WORKERS))

  # Each worker logs to a file of its own, so a failed test's slice of the log
  # (save_test_log) holds only its own requests.
  cattr_accessor :worker_log, instance_writer: false, default: Rails.application.paths["log"].first
  parallelize_setup do |worker|
    self.worker_log = Rails.root.join("log/test-#{worker}.log").to_s
    Rails.logger.broadcasts.dup.each { Rails.logger.stop_broadcasting_to(it) }
    Rails.logger.broadcast_to(ActiveSupport::TaggedLogging.new(ActiveSupport::Logger.new(worker_log)))
  end

  # Every Selenium browser this suite starts waits 30 seconds for an answer
  # unless it asks for another wait (BrowserGoneTest), never Selenium's two
  # minutes, and pins TMPDIR=/dev/shm on its ChromeDriver service via Selenium
  # 4.53+'s official Service#env (#17395) so Chrome's profile stays in /dev/shm
  # even if a browser starts outside before_setup..after_teardown (#1050).
  def self.driven_by(driver_type, **options, &capabilities)
    if driver_type == :selenium
      driver_options = { timeout: 30 }.merge(options[:options] || {})
      driver_options[:service] ||= Selenium::WebDriver::Service.chrome(env: { "TMPDIR" => SCRATCH }) if SCRATCH
      options = options.merge(options: driver_options)
    end
    super(driver_type, **options, &capabilities)
  end

  # Selenium waits two minutes for each answer from the browser. One that has
  # stopped answering answers nothing again, so a shorter wait bounds what it
  # costs before it is let go (after_teardown).
  driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ] do |options|
    options.binary = SystemBrowserExecutable.find!("CHROME_BIN", SystemBrowserExecutable::CHROME)
    options.add_argument("--no-sandbox")
    ChromeSharedMemory.arguments(workers: WORKERS).each { options.add_argument(it) }
    options.add_argument("--force-prefers-reduced-motion")
    options.add_option("goog:loggingPrefs", { browser: "ALL" })
  end

  # Every system test shares the single default :selenium Chrome per worker:
  # phone and Hotwire Native classes emulate device metrics, touch and user
  # agent via CDP in setup and clear them in teardown, so no extra Chrome is
  # spawned per worker.
  class_attribute :emulated_device, default: nil
  class_attribute :emulated_user_agent, default: nil

  def self.emulate_phone(width: 390, height: 844, scale: 3)
    self.emulated_device = { width:, height:, deviceScaleFactor: scale, mobile: true }.freeze
  end

  def self.emulate_native_app(user_agent)
    emulate_phone
    self.emulated_user_agent = user_agent
  end

  include OmniAuthTestHelper
  include ChromeDriverUnanswered
  include BrowserGone

  # Home is the directory's cards; a test of the agents' threads as a list chooses it, as the person does.
  def choose_the_list
    visit conversations_path(lens: "list")
  end

  # The app's public address is the test server's, as APP__URL is the real one's:
  # OmniAuth builds its redirects on it.
  #
  # The first test of a worker, and the first after a browser was let go,
  # starts Chrome here: the driver opens the window as it is made. A Chrome
  # that has not started within the 30 seconds, whose driver never takes
  # the connection (#1071), or that Selenium says can't be reached (#764),
  # fails the test once, saying why, and
  # nothing after asks for it again: Capybara keeps no session whose driver
  # failed, so each ask would start another Chrome (#1025).
  setup do
    @app_url = Rails.application.config.x.app[:url]
    @toast_dismiss_ms = ApplicationHelper.toast_dismiss_ms
    Rails.application.config.x.app[:url] = Capybara.current_session.server.base_url
    # Notice toasts remove themselves after 6 s in production (layouts/_flash,
    # toast_controller.js). Under CI load, settled-page waits can outlast 6 s
    # before an assertion reads the flash; 0 tells toast_controller to keep it.
    ApplicationHelper.toast_dismiss_ms = 0
    apply_device_emulation if emulated_device || emulated_user_agent
  rescue Net::ReadTimeout, Net::OpenTimeout, Selenium::WebDriver::Error::WebDriverError => error
    @no_browser = browser_error_summary(error)
  end
  # Out of the rescue, and the cause kept as words alone, so the failure carries no socket a parallel worker can't send back.
  setup do
    flunk "Chrome did not start: #{@no_browser}#{load_average}" if @no_browser
  end
  teardown do
    Rails.application.config.x.app[:url] = @app_url
    ApplicationHelper.toast_dismiss_ms = @toast_dismiss_ms
  end

  # Sign out goes on to the provider (SessionsController#destroy): here, to the stand-in the browser can reach,
  # one per worker, started when first asked for.
  def self.browser_ajent
    @browser_ajent ||= BrowserAjent.new.tap { it.server = Capybara::Server.new(it).boot }
  end

  def browser_ajent = ApplicationSystemTestCase.browser_ajent

  setup do
    browser_ajent.forget
    stub_ajent_discovery(end_session_endpoint: "#{browser_ajent.base_url}/logout", authorization_endpoint: "#{browser_ajent.base_url}/authorize")
  end

  # Where this test's part of its worker's log begins (save_test_log).
  def before_setup
    @tmpdir, ENV["TMPDIR"] = ENV["TMPDIR"], SCRATCH if SCRATCH
    @test_log_start = File.size?(worker_log) || 0
    super
  end

  # A test can end while its last request is still being answered (one that
  # checks what reached the sidecar, say), and its page can start another (a
  # read, a stream reconnecting, a send the test never waited for). Answered
  # after Capybara's reset clears the cookies, its session cookie arrives and
  # the next test starts signed in as someone the rollback removed (#61).
  # Answered after WebMock forgets this test's stubs and what was asked, in
  # Minitest's teardown, it counts against the next test: a suggestion's send
  # to a thread with the same sidecar id failed conversation_test's paused
  # refusal (seed 10597). So the page is left first, then every answer comes,
  # and only then do WebMock and Capybara forget, even when waiting fails
  # (Capybara's 60 seconds).
  def teardown
    begin
      leave_the_page unless @no_browser
    ensure
      drain_action_cable
    end
  ensure
    clear_device_emulation
    super
  end

  def using_session(name_or_session, &block)
    super do
      apply_device_emulation if emulated_device || emulated_user_agent
      yield
    end
  end

  def apply_device_emulation
    browser = page.driver.browser
    if emulated_device
      browser.execute_cdp("Emulation.setDeviceMetricsOverride", **emulated_device)
      browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true)
    end
    if emulated_user_agent
      # Chromium's Network.setUserAgentOverride applies to the page target, not a
      # Service Worker's navigation fetch; enable Network and bypass SW while
      # emulating a UA (WKWebView has no Service Worker anyway).
      browser.execute_cdp("Network.enable")
      browser.execute_cdp("Network.setBypassServiceWorker", bypass: true)
      browser.execute_cdp("Network.setUserAgentOverride", userAgent: emulated_user_agent)
    end
    @emulation_applied = true
  end

  def clear_device_emulation
    return unless @emulation_applied && !@no_browser
    browser = Capybara.current_session.driver.browser
    if emulated_device
      browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
      browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
      browser.execute_cdp("Emulation.setEmulatedMedia", features: [])
    end
    if emulated_user_agent
      browser.execute_cdp("Network.setUserAgentOverride", userAgent: "")
      browser.execute_cdp("Network.setBypassServiceWorker", bypass: false)
    end
  ensure
    @emulation_applied = false
  end
  def after_teardown
    session = Capybara.current_session unless @no_browser
    super
    ActOnSettledPage.clear_console(session) if session
    if session && Capybara.current_driver == ApplicationSystemTestCase.driver.name &&
       session.driver.respond_to?(:restore_resized_windows)
      session.driver.restore_resized_windows
    end
  ensure
    quit_extra_sessions
    ENV["TMPDIR"] = @tmpdir if SCRATCH
  end

  # A browser that stopped answering is let go here (BrowserGone), so
  # Capybara's reset does not wait it out again.
  def leave_the_page
    session = Capybara.current_session
    session.driver.browser.navigate.to("about:blank") if session.driver.is_a?(Capybara::Selenium::Driver)
    session.server&.wait_for_pending_requests
  end

  # Action Cable runs connection and subscription callbacks on its own worker
  # pool, outside Capybara's pending-request count. Close live sockets without
  # reconnect, restart the server to halt the pool, and wait for in-flight cable
  # work to finish before super hands off to rollback and unpin_connection!.
  def drain_action_cable
    worker_pool = ActionCable.server.websocket_server.worker_pool
    ActionCable.server.each_connection { it.close(reason: ActionCable::INTERNAL[:disconnect_reasons][:server_restart], reconnect: false) }
    ActionCable.server.restart
    timeout = Capybara.default_max_wait_time
    worker_pool.executor.wait_for_termination(timeout) or raise "Action Cable workers still running after #{timeout}s"
  end

  # Asking a browser that stopped answering for a picture only waits again.
  # Beside the picture go the page and what its console said, so a failure in
  # CI shows what the browser saw: CI run 8909 kept nothing to say why. And
  # the test's own part of log/test.log, which says what the server and its
  # cable did: the whole log is tens of megabytes (CI run 10181).
  def take_failed_screenshot
    save_test_log if failed?
    return if @no_browser
    super
    save_failure_evidence if failed? && Capybara::Session.instance_created?
  end

  # The page shows a message the moment it is sent, before the request
  # reaches the server: a test that checks the request waits for it.
  # A change shown by broadcast alone (Message, Cancel) is missed if the page's
  # streams are not connected yet when it is pressed.
  def wait_for_live_updates = assert_no_selector("turbo-cable-stream-source:not([connected])", visible: :all)

  # Turbo can expose the destination before it lets the new page receive clicks
  # (ActOnSettledPage); for a test that acts some other way.
  def wait_for_settled_turbo = ActOnSettledPage.wait(page)

  # Fails, saying what it waited for, when the time runs out: a wait that ran
  # out quietly let the test go on and fail later at something else (CI 10108,
  # an empty list at canvas_test's `sent.sole`).
  def wait_until(what = nil, within: Capybara.default_max_wait_time, observed: nil, &condition)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    sleep 0.05 until (met = condition.call) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    detail = observed ? " (last observed: #{observed.call.inspect})" : ""
    assert met, "waited #{within} seconds for #{what || "the condition at #{condition.source_location.join(":").delete_prefix("#{Rails.root}/")}"}#{detail}"
  end

  # Waits for a stubbed request to push onto a Queue, failing with what was
  # expected when Capybara's wait runs out instead of polling with sleep.
  def take_request(queue, what = "the request")
    value = queue.pop(timeout: Capybara.default_max_wait_time)
    assert !value.nil?, "waited #{Capybara.default_max_wait_time} seconds for #{what}"
    value
  end

  # The composer as a person meets it: its controller connected (Enter sends)
  # and no message of its own on the way.
  def wait_for_ready_composer
    wait_until("the composer to be ready") do
      page.evaluate_script("!!window.Stimulus?.getControllerForElementAndIdentifier(document.querySelector('#composer:not([aria-busy])'), 'composer')")
    end
  end

  # Sign-up is open, and puts someone new in a self-serve workspace (Admission),
  # where most connectors, computers and channels are not offered. So whoever a
  # test signs in as is someone the install already knows, in an ordinary
  # workspace, as the integration tests' sign_in_via_ajent does: every way a
  # system test signs in mocks the provider here first. `ordinary: false` signs up
  # someone new.
  def mock_ajent_auth(ordinary: true, **options)
    super(**options)
    browser_ajent.id_token = options[:id_token]
    auth = OmniAuth.config.mock_auth[:ajent]
    User.find_or_create_by!(oidc_sub: auth.uid) { it.email = auth.info.email } if ordinary # tenancy-ok: the test's own person
  end

  def sign_in_via_ajent(**options)
    mock_ajent_auth(**options)
    visit "/auth/ajent/callback"
  end

  private
    def load_average = File.exist?("/proc/loadavg") ? " (load average #{File.read("/proc/loadavg").split.first(3).join(" ")})" : ""

    def save_failure_evidence
      save_html
      File.write("#{absolute_path}.console.log", browser_console)
    end

    def save_test_log
      FileUtils.mkdir_p(File.dirname(absolute_path))
      File.open(worker_log) do |log|
        log.seek([ @test_log_start.to_i, log.size ].min)
        File.write("#{absolute_path}.log", log.read)
      end
    end

    def browser_console
      ActOnSettledPage.console_entries(page).map { "#{Time.at(it.timestamp / 1000.0).utc.iso8601(3)} #{it.level} #{it.message}\n" }.join
    end

    # Quitting asks the hung browser to close, which times out too, though by
    # then Capybara has dropped it and stopped its driver. The second quit,
    # with no browser left to ask, clears the session. Never create a session
    # just to quit it when startup failed.
    def quit_browser
      session = live_browser_session or return
      session.quit
    rescue Net::ReadTimeout, ChromeDriverUnanswered::Error
      session.quit
    end

    # Capybara keeps every session in its pool until the worker exits, each with
    # its own chromedriver and Chrome. With five named drivers and named
    # sessions (using_session), four workers held 18-24 Chromes at once and hit
    # the 4096-pid container cap. Quit and drop every pooled session except the
    # worker's default browser after each test.
    def quit_extra_sessions
      default_key = "#{ApplicationSystemTestCase.driver.name}:default:#{Capybara.app.object_id}"
      pool = Capybara.send(:session_pool)
      pool.keys.each do |key|
        next if key == default_key

        session = pool.delete(key)
        begin
          session.quit
        rescue Net::ReadTimeout, ChromeDriverUnanswered::Error
          session.quit
          raise
        end
      end
    end
end
