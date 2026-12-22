require_relative "capybara_server_boot"

# Upstream patch for Capybara::Selenium::PersistentClient (capybara 3.40.0 /
# master) + Selenium::WebDriver::Remote::Http::Default (selenium-webdriver
# 4.55.0; upstream issues drafted for filing).
#
# Why: Capybara::Selenium::Driver only forwards options[:timeout] as
# read_timeout to PersistentClient, leaving open_timeout at Selenium's 60 s
# default and Net::HTTP's keep_alive_timeout at Ruby's 2 s default. After any
# >2 s pause in Ruby (DB setup, jobs), Net::HTTP closes its open socket and
# re-dials ChromeDriver's 5-slot listen queue mid-test (#1071). Bounding
# open_timeout to read_timeout and keeping the socket open for 60 s avoids
# needless reconnects; if ChromeDriver still refuses connections mid-test, fail
# that test loudly once (never skip) and drop the browser so the next test
# starts fresh. Any other OpenTimeout is unchanged.
#
# Delete the initialize/new_http_client overrides when capybara's
# PersistentClient forwards open_timeout and raises keep_alive_timeout (or
# selenium-webdriver exposes keep_alive_timeout on Http::Default).
module ChromeDriverUnanswered
  KEEP_ALIVE_TIMEOUT = 60

  class Error < Net::OpenTimeout; end

  # Prepended to Selenium's HTTP client, whose server_url is the driver.
  module Client
    def initialize(client_config: nil, open_timeout: nil, read_timeout: nil)
      open_timeout = read_timeout if client_config.nil? && open_timeout.nil? && read_timeout
      super(client_config:, open_timeout:, read_timeout:)
    end

    private
      def new_http_client
        super.tap { it.keep_alive_timeout = KEEP_ALIVE_TIMEOUT }
      end

      def request(verb, url, *)
        super
      rescue Net::OpenTimeout => error
        raise if error.is_a?(Error) || [ url.host, url.port ] != [ server_url.host, server_url.port ]
        raise Error, "ChromeDriver at #{server_url.host}:#{server_url.port} did not take the connection"
      end
  end

  # Included in the system test case: fail loudly once, naming the driver and
  # host load, and drop the browser so the next test starts fresh (#1025, #1071).
  def capture_exceptions
    super do
      yield
    rescue Error => error
      @no_browser = true
      quit_browser
      load = File.exist?("/proc/loadavg") ? " (load average #{File.read("/proc/loadavg").split.first(3).join(" ")})" : ""
      flunk "ChromeDriver did not take the connection: #{error.message}#{load}"
    end
  end
end

Selenium::WebDriver::Remote::Http::Default.prepend(ChromeDriverUnanswered::Client)
