require "test_helper"

# The Slack app's manifest is the live app's, and stays one with the code it signs in for: its
# redirect is the connectors' callback, its token rotation is what the
# gallery entry expects, and its scopes are the ones the entry asks for.
class SlackAppManifestTest < ActiveSupport::TestCase
  # The live app's, all 35.
  SCOPES = %w[
    search:read channels:read channels:history channels:write groups:read groups:history groups:write
    im:read im:history im:write mpim:read mpim:history mpim:write chat:write reactions:read reactions:write
    pins:read pins:write bookmarks:read bookmarks:write reminders:read reminders:write files:read files:write
    canvases:read canvases:write lists:read lists:write users:read users:read.email users.profile:read
    users.profile:write usergroups:read emoji:read team:read
  ].freeze

  setup do
    @manifest = YAML.load_file(Rails.root.join("config/slack/app_manifest.yml"))
    @entry = DurableAssistants.config(:connectors, :gallery, :slack_web)
  end

  test "its one redirect is the connectors' callback on acn.test" do
    path = Rails.application.routes.url_helpers.connectors_callback_path
    assert_equal [ "https://acn.test#{path}" ], @manifest.dig("oauth_config", "redirect_urls")
  end

  test "it rotates tokens as the gallery entry expects, with no socket mode and no bot" do
    assert_equal @entry[:rotating_refresh].present?, @manifest.dig("settings", "token_rotation_enabled")
    assert_equal [ false, false, false ], @manifest["settings"].values_at("socket_mode_enabled", "org_deploy_enabled", "is_mcp_enabled")
    assert_equal false, @manifest.dig("oauth_config", "pkce_enabled")
    assert_nil @manifest.dig("oauth_config", "scopes", "bot")
    assert_nil @manifest["features"]
  end

  test "its user scopes are the live app's 35, and the ones the gallery entry asks for" do
    scopes = @manifest.dig("oauth_config", "scopes", "user")
    assert_equal 35, SCOPES.uniq.size
    assert_equal SCOPES.sort, scopes.sort
    assert_equal @entry[:scope].split.sort, scopes.sort
  end

  # search.messages takes search:read alone; Slack's search:read.* open another search, for listed apps only.
  test "its user scopes cover every method the connector calls, and search is the one search.messages takes" do
    scopes = @manifest.dig("oauth_config", "scopes", "user")
    kinds = %w[ channels groups mpim im ]
    needed = %w[ search:read users:read chat:write im:write mpim:write ] + kinds.product(%w[ read history ]).map { it.join(":") }
    assert_empty needed - scopes
    assert_empty scopes.grep(/\Asearch:read\./)
  end
end
