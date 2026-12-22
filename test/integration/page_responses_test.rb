require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A visitor's answers on a published page reach its agent as one untrusted
# message (Conversation#receive), and go nowhere else.
class PageResponsesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  SAME = { "Origin" => "null", "Sec-Fetch-Site" => "same-origin" }.freeze

  setup do
    install_sidecar_settings
    @agent = create_user(name: "Alice").agents.sole
    create_conversation(@agent)
    @page = @agent.pages.create!(title: "Rule 1", format: "html",
      body: "<input name=verdict><input name=_method value=delete><input name=authenticity_token><input name=authenticity_token[]>")
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json }
    }
    @forgery, ActionController::Base.allow_forgery_protection = ActionController::Base.allow_forgery_protection, true
  end

  teardown do
    ActionController::Base.allow_forgery_protection = @forgery
    remove_sidecar_settings
  end

  test "the page cannot put its own _method or authenticity_token field in our form" do
    get "/p/#{@page.token}"
    assert_select "input[name=verdict]", 1
    assert_select "input[name^=_method]", 0
    assert_select "input[name^=authenticity_token]", 1
  end

  test "a response reaches the agent once, untrusted, and nothing is sent outward" do
    post "/p/#{@page.token}/responses", params: { verdict: "pass", authenticity_token: "x" }, headers: SAME
    assert_response :success
    assert_equal({ "verdict" => "pass" }, @page.responses.sole.fields)
    perform_enqueued_jobs(only: PageResponseJob)

    content = @submissions.sole["content"]
    [ "[Page from a visitor to your page \"Rule 1\".", Conversation::UNTRUSTED.strip, "\"verdict\": \"pass\"" ].each { assert_includes content, it }
    assert_empty ActionMailer::Base.deliveries
  end

  test "another site's post, an unknown page and an oversized response store nothing" do
    post "/p/#{@page.token}/responses", params: { verdict: "x" }, headers: { "Sec-Fetch-Site" => "cross-site" }
    assert_not response.successful?
    post "/p/#{"x" * 32}/responses", headers: SAME
    assert_response :not_found
    post "/p/#{@page.token}/responses", params: { verdict: "x" * Page::Response::LIMIT }, headers: SAME
    assert_response :content_too_large
    assert_equal 0, Page::Response.count
  end

  test "posts are limited to 10 a minute per address, unknown pages included" do
    10.times { post "/p/#{"x" * 32}/responses", headers: SAME }
    assert_response :not_found
    post "/p/#{"x" * 32}/responses", headers: SAME
    assert_response :too_many_requests
  end
end
