require "test_helper"

class Workspace::KongGatewayTest < ActiveSupport::TestCase
  setup do
    @workspace = Workspace.create!(name: "Acme")
  end

  test "normalizes base URL, encrypts virtual key, and exposes only a last-4 hint" do
    assert @workspace.update(
      kong_base_url: "  https://gateway.example.com/bedrock/v1/  ",
      kong_virtual_key: "  vk-secret-1234abcd  "
    )
    @workspace.reload

    assert @workspace.kong_gateway_configured?
    assert_equal "https://gateway.example.com/bedrock", @workspace.kong_base_url
    assert_equal "vk-secret-1234abcd", @workspace.kong_virtual_key
    assert_equal "abcd", @workspace.kong_virtual_key_hint

    raw = Workspace.connection.select_value(
      "SELECT kong_virtual_key FROM workspaces WHERE id = #{@workspace.id}"
    )
    assert_not_equal "vk-secret-1234abcd", raw
  end

  test "requires base URL and virtual key together to prevent mixing custom URL with install key" do
    assert_not @workspace.update(kong_base_url: "https://gateway.example.com/bedrock")
    assert_includes @workspace.errors[:kong_virtual_key], "is required when setting a Kong base URL"

    @workspace.reload
    assert_not @workspace.update(kong_virtual_key: "vk-only-key")
    assert_includes @workspace.errors[:kong_base_url], "is required when setting a Kong virtual key"
  end

  test "rejects unsafe or internal base URLs unless matching the install Kong host" do
    %w[
      http://gateway.example.com/bedrock
      https://127.0.0.1/bedrock
      https://10.0.0.5/bedrock
      https://localhost/bedrock
      https://user:pass@gateway.example.com/bedrock
      not-a-url
    ].each do |bad_url|
      assert_not @workspace.update(kong_base_url: bad_url, kong_virtual_key: "vk-test-key"), bad_url
      assert @workspace.errors[:kong_base_url].any?, bad_url
    end

    previous = ENV["KONG_BASE_URL"]
    ENV["KONG_BASE_URL"] = "http://kong-internal:8000/bedrock"
    assert @workspace.update(kong_base_url: "http://kong-internal:8000/bedrock", kong_virtual_key: "vk-test-key")
  ensure
    ENV["KONG_BASE_URL"] = previous
  end

  test "clear_kong_gateway! removes both fields" do
    @workspace.update!(kong_base_url: "https://gateway.example.com/bedrock", kong_virtual_key: "vk-secret-9999")
    @workspace.clear_kong_gateway!
    @workspace.reload

    assert_not @workspace.kong_gateway_configured?
    assert_nil @workspace.kong_base_url
    assert_nil @workspace.kong_virtual_key
  end
end
