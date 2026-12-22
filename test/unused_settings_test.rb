require "test_helper"

# Settings neither install sets, deleted rather than kept as knobs nobody
# turns.
# Each is gone from the code that read it, from .env.example and from what
# bin/agent hands the sidecar, so none comes back unnoticed.
class UnusedSettingsTest < ActiveSupport::TestCase
  GONE = %w[
    APP__OWNER_APPROVAL_AGENTS APP__INSIDE_CONCOURSE_NETWORKS
    MAIL__ALARMS_FROM MAIL__ATTACHMENT_LIMIT_MB MAIL__ATTACHMENTS_LIMIT_MB
    MXROUTE__CALDAV_URL CONNECTORS__GOOGLE__PICKER_API_KEY
    PI_DURABLE__NAMED_COMPUTER_AGENT_ID PI_DURABLE__NAMED_COMPUTER
    APP__DISABLED_TOOLS APP__ASKS_EVERY
  ].freeze
  # The sidecar's: read only through bin/agent, which no longer passes them.
  SIDECAR_GONE = %w[
    AGENT_CONFIG AGENT_COMPACT_AT_TOKENS AGENT_MAX_REQUESTS AGENT_REQUEST_IDLE_MS
    SPRITES_IDLE_MS SPRITES_BOOT_MS SPRITES_KEEPALIVE_MS SPRITES_SCREEN_WAIT_MS SPRITES_CDP_PORT
  ].freeze
  READ = /creds\.(?:option|require)\(\s*:(\w+)\s*,\s*:(\w+)/

  test "no install setting nobody sets is read, or offered in .env.example" do
    read = Dir[Rails.root.join("{config,app,lib}/**/*.{yml,rb,erb}")].flat_map do |path|
      File.read(path).scan(READ).map { |service, key| "#{service}__#{key}".upcase }
    end
    assert_operator read.size, :>=, 10, "the scan has stopped seeing settings"
    listed = Rails.root.join(".env.example").readlines.filter_map { |line| line[/\A(?:# )?([A-Z][A-Z0-9_]*)=/, 1] }

    assert_empty GONE & read, "still read"
    assert_empty (GONE + SIDECAR_GONE) & listed, "still in .env.example"
  end

  test "bin/agent hands the sidecar none of its deleted knobs" do
    agent = Rails.root.join("bin/agent").read
    assert_includes agent, "SPRITES_RELAY", "the scan has stopped reading what bin/agent passes"
    SIDECAR_GONE.each { |name| assert_not_includes agent, name }
  end

  test "Google's Picker has no routes" do
    helpers = Rails.application.routes.named_routes.names.map(&:to_s)
    assert_includes helpers, "connector_gmail_reply_grants", "the scan has stopped seeing connector routes"
    assert_empty helpers.grep(/picker\z|picked_files\z/).grep(/\Aconnector_/)
  end
end
