require "test_helper"

# Slack's Web API (DurableAssistants::Slack): every method a POST of a form
# with the user token as a Bearer header; a rate limit waited out once, as
# long as Slack's Retry-After asks, then a failure naming Slack's code.
class SlackTest < ActiveSupport::TestCase
  TOKEN = "xoxp-test-5521".freeze

  setup do
    @sent, @waits, @answers = [], [], []
    @post, @wait = DurableAssistants::Slack.method(:post), DurableAssistants::Slack.method(:wait)
    sent, answers = @sent, @answers
    DurableAssistants::Slack.define_singleton_method(:post) { |token, method, params| sent << [ token, method, params ]; answers.shift }
    waits = @waits
    DurableAssistants::Slack.define_singleton_method(:wait) { |seconds| waits << seconds }
  end

  teardown do
    DurableAssistants::Slack.define_singleton_method(:post, @post)
    DurableAssistants::Slack.define_singleton_method(:wait, @wait)
    DurableAssistants::Slack.singleton_class.send(:private, :post, :wait)
  end

  test "a method goes as a form with the token, and Slack's JSON comes back" do
    @answers << ok(channels: [ { id: "C1" } ])

    answer = DurableAssistants::Slack.request(TOKEN, "conversations.list", types: "im", cursor: nil)

    assert_equal [ [ TOKEN, "conversations.list", { types: "im", cursor: nil } ] ], @sent
    assert_equal "C1", answer["channels"].sole["id"]
  end

  test "the form is posted with the Bearer token, its nil fields left out" do
    seen = nil
    DurableAssistants::Slack.define_singleton_method(:post, @post)
    Net::HTTP.singleton_class.alias_method(:__slack_start, :start)
    Net::HTTP.define_singleton_method(:start) do |*, **, &block|
      block.call(Object.new.tap { |http| http.define_singleton_method(:request) { |request| seen = request; SlackTest.ok_response(ok: true) } })
    end

    DurableAssistants::Slack.request(TOKEN, "chat.postMessage", channel: "C1", text: "Hi", thread_ts: nil)

    assert_equal "https://slack.com/api/chat.postMessage", seen.uri.to_s
    assert_equal "POST", seen.method
    assert_equal "Bearer #{TOKEN}", seen["Authorization"]
    assert_equal({ "channel" => "C1", "text" => "Hi" }, URI.decode_www_form(seen.body).to_h)
  ensure
    Net::HTTP.singleton_class.alias_method(:start, :__slack_start)
    Net::HTTP.singleton_class.remove_method(:__slack_start)
  end

  test "a rate limit is waited out once, for as long as Slack asks, then the call goes again" do
    @answers << limited(7) << ok(ok: true, ts: "1.2")

    assert_equal "1.2", DurableAssistants::Slack.request(TOKEN, "chat.postMessage", channel: "C1", text: "Hi")["ts"]
    assert_equal [ 7 ], @waits
    assert_equal 2, @sent.size
  end

  test "a second rate limit fails with Slack's code and the wait, and is not tried a third time" do
    @answers << limited(3) << limited(9)

    error = assert_raises(DurableAssistants::Slack::Error) { DurableAssistants::Slack.request(TOKEN, "search.messages", query: "lease") }
    assert_equal "Slack refused search.messages: ratelimited, retry after 9s", error.message
    assert_equal 2, @sent.size
  end

  test "a wait longer than 15 seconds fails at once, with the seconds Slack asked for" do
    @answers << limited(16)

    error = assert_raises(DurableAssistants::Slack::RateLimited) { DurableAssistants::Slack.request(TOKEN, "search.messages", query: "lease") }
    assert_equal 16, error.seconds
    assert_empty @waits

    @answers << limited(15) << ok
    DurableAssistants::Slack.request(TOKEN, "search.messages", query: "lease")
    assert_equal [ 15 ], @waits
  end

  test "an answer that is not JSON is reported and leaves the call unanswered" do
    @answers << Net::HTTPOK.new("1.1", "200", "OK").tap { |page| page.define_singleton_method(:body) { "<html>" } }

    assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Slack::Unanswered) { DurableAssistants::Slack.request(TOKEN, "chat.postMessage", channel: "C1", text: "Hi") }
    end
  end

  test "ok: false fails with Slack's error code; a token Slack turns away is Unauthorized" do
    @answers << ok(ok: false, error: "channel_not_found")
    error = assert_raises(DurableAssistants::Slack::Error) { DurableAssistants::Slack.request(TOKEN, "conversations.history", channel: "C9") }
    assert_equal "Slack refused conversations.history: channel_not_found", error.message

    @answers << ok(ok: false, error: "token_expired")
    assert_raises(DurableAssistants::Slack::Unauthorized) { DurableAssistants::Slack.request(TOKEN, "users.info", user: "U1") }
  end

  def self.ok_response(json) = Net::HTTPOK.new("1.1", "200", "OK").tap { |ok| ok.define_singleton_method(:body) { json.to_json } }

  private
    def ok(**json) = self.class.ok_response({ ok: true }.merge(json))

    def limited(seconds)
      Net::HTTPTooManyRequests.new("1.1", "429", "Too Many Requests").tap { |response| response["Retry-After"] = seconds.to_s }
    end
end
