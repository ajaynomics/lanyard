# A Chrome that died partway through a test (Selenium: invalid session id, or
# chrome not reachable) or stopped answering (its driver gave no answer within
# its timeout, Unanswered) answers nothing again (#764). Kept, a dead one failed its test's
# every later step and, its session still in Capybara's pool, every later
# test's reset in that worker; a silent one was asked to leave its page and
# then to quit, each waiting out the timeout again. So the test fails once,
# saying which and the host's load, and the browser is let go at once: its
# processes, found by the profile only its session has, are stopped, and then
# its session ends, which a browser already gone answers at once. The next
# test starts a fresh one.
module BrowserGone
  NOT_REACHABLE = /chrome not reachable|not connected to DevTools/

  # Only a request to the browser's driver: a service a test stands in for
  # (voip.ms, say) times out as the test's own failure, its browser untouched.
  class Unanswered < Net::ReadTimeout
    def message = io || super
  end

  # Prepended to Selenium's HTTP client, whose server_url is the driver.
  module Client
    private
      def request(verb, url, *)
        super
      rescue Net::ReadTimeout => error
        raise if error.is_a?(Unanswered) || [ url.host, url.port ] != [ server_url.host, server_url.port ]
        raise Unanswered, "ChromeDriver at #{server_url.host}:#{server_url.port} gave no answer within #{read_timeout} s"
      end
  end

  def capture_exceptions
    super do
      yield
    rescue Unanswered, Selenium::WebDriver::Error::InvalidSessionIdError, Selenium::WebDriver::Error::SessionNotCreatedError, Selenium::WebDriver::Error::UnknownError => error
      raise if @no_browser || (error.is_a?(Selenium::WebDriver::Error::UnknownError) && !error.message.match?(NOT_REACHABLE))
      @no_browser = browser_error_summary(error)
      stop_chrome
      quit_browser
      flunk "The browser #{error.is_a?(Unanswered) ? "stopped answering" : "went away"}: #{@no_browser}#{load_average}"
    end
  end

  private
    # Keep the cause line Selenium puts second (e.g. "session not created\nfrom chrome not reachable"),
    # and drop its parenthetical "(Session info: ...)" footer.
    def browser_error_summary(error)
      lines = error.message.to_s.lines.map(&:strip).reject { it.empty? || it.start_with?("(") }
      "#{error.class}: #{lines.first(2).join(": ")}"
    end

    # Look up an already-created session without triggering Capybara's default proc,
    # which would start another Chrome after startup failed.
    def live_browser_session
      return Capybara.current_session if Capybara.send(:specified_session)
      pool = Capybara.send(:session_pool)
      key = "#{Capybara.current_driver}:#{Capybara.session_name}:#{Capybara.app.object_id}"
      pool[key] if pool.key?(key)
    end

    # Its capabilities are the session's own, kept since it started: reading them asks the browser nothing.
    # Never call driver.browser, which starts a fresh Chrome if startup raised before @browser was set.
    def stop_chrome
      driver = live_browser_session&.instance_variable_get(:@driver)
      browser = driver.instance_variable_get(:@browser) if driver.is_a?(Capybara::Selenium::Driver)
      profile = browser.capabilities["chrome"]&.fetch("userDataDir", nil) if browser.respond_to?(:capabilities)
      system("pkill", "-KILL", "-f", "--", Regexp.escape(profile)) if profile
    end
end

Selenium::WebDriver::Remote::Http::Default.prepend(BrowserGone::Client)
