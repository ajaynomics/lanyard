require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# One look: the marketing site's faces, colours and mark come from one set of variables (brand.css),
# which the site and the app both load, so the signed-in app can wear them.
class OneLookTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  SITE = { "ground" => "#FBFAF7", "ink" => "#1C2420", "green" => "#1E3B2F", "accent" => "#C2501A", "paper" => "#FFFFFF" }.freeze

  test "brand.css holds the site's faces and colours, and no other stylesheet declares its own" do
    brand = asset("brand.css")
    SITE.each { |name, value| assert_includes brand, "--site-#{name}: #{value};" }
    assert_equal 4, brand.scan("@font-face").size
    %w[ tokens.css sign_in.css ].each do |sheet|
      assert_no_match(/--site-[a-z-]+:|@font-face/, asset(sheet), "#{sheet} declares no face or site colour of its own")
    end
  end

  test "a page for someone outside, in the paperwork look, loads the same faces" do
    agent = create_user(name: "Alice").agents.sole
    page = agent.pages.create!(title: "Rule 1", format: "html", body: "<p>Hello</p>")
    with_setting(:app, :paperwork_look, true) { get "/p/#{page.token}" }
    assert_response :ok
    assert_select "html.paperwork"
    assert_select "link[rel=stylesheet][href*='/brand-']"
  end

  private
    def asset(name) = Rails.application.assets.load_path.find(name).content
end
