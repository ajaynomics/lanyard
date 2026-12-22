require "test_helper"
require "bundler/audit/configuration"

class BundlerAuditConfigTest < ActiveSupport::TestCase
  ADVISORY_ID = /\A(?:CVE-\d{4}-\d{4,}|GHSA-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}|OSVDB-\d+)\z/i

  test "config/bundler-audit.yml loads cleanly and ignores only real advisory identifiers" do
    config = Bundler::Audit::Configuration.load(Rails.root.join("config/bundler-audit.yml").to_s)
    invalid = config.ignore.reject { it.match?(ADVISORY_ID) }

    assert_empty invalid, "unexpected placeholder or non-advisory entries in config/bundler-audit.yml: #{invalid.join(', ')}"
  end
end
