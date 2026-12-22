# A browser whose page never empties on Capybara's reset (about:blank never
# comes, Capybara::Selenium::Driver#reset!) stays wedged. Kept as the worker's
# browser, it failed every later test's reset the same way: 33 tests after one
# in a CI run. So its own test still fails with that error, and the
# browser is quit first; the next test starts a fresh one. A browser that
# stopped answering as it quits is let go as quit_browser lets it go.
module WedgedReset
  TIMED_OUT = "Timed out waiting for Selenium session reset"

  # Prepended to Capybara::Session.
  def reset!
    super
  rescue Capybara::ExpectationNotMet => error
    raise unless error.message == TIMED_OUT
    begin
      quit
    rescue Net::ReadTimeout, ChromeDriverUnanswered::Error
      quit
    end
    raise
  end
end

Capybara::Session.prepend(WedgedReset)
