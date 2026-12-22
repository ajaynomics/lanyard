require "capybara"

# Upstream patch for teamcapybara/capybara (unfixed in 3.40.0 and master as of
# 2026-12-11; upstream issue drafted for filing).
#
# Why: Capybara::Server#boot polls responsive? for up to 60 seconds while Falcon
# binds its loopback port, but Capybara::Server::Checker sets read_timeout: 2
# without setting open_timeout (leaving Ruby's 60 s default) and
# Capybara::Server#responsive? rescues SystemCallError, Net::ReadTimeout and
# OpenSSL::SSL::SSLError but not Net::OpenTimeout. A single stalled loopback
# connect during boot therefore aborts setup (e.g. ConnectorsTest:20) instead of
# retrying within the boot window.
#
# Delete when: a released capybara sets open_timeout on Capybara::Server::Checker
# and rescues Net::OpenTimeout in Capybara::Server#responsive?.
module CapybaraServerBoot
  module Checker
    private
      def make_request(**options, &block)
        super(**{ open_timeout: 2 }.merge(options), &block)
      end
  end

  module Server
    def responsive?
      super
    rescue Net::OpenTimeout
      false
    end
  end
end

Capybara::Server::Checker.prepend(CapybaraServerBoot::Checker)
Capybara::Server.prepend(CapybaraServerBoot::Server)
