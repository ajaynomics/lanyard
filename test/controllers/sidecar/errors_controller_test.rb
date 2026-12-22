require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Operator error signals from the sidecar (POST /agent/errors): tenancy-free,
# inside the host only with RAILS_TOKEN, validated category from a fixed list
# that holds every category the sidecar sends; a refused report is itself reported,
# message truncated to 200 chars, reported through Rails.error.report.
class Sidecar::ErrorsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "a valid operator error reports through Rails.error, truncates message to 200 chars, and answers 204" do
    reported = []
    subscriber = Struct.new(:events) do
      def report(error, handled:, severity:, context:, source: nil)
        events << { error: error, handled: handled, severity: severity, context: context }
      end
    end.new(reported)

    long_message = "sidecar: ERROR: Claude own route primary refused 3 times: #{"x" * 300}"
    Rails.error.subscribe(subscriber)
    post "/agent/errors", params: { category: "claude_route_refused", message: "  #{long_message}  " },
      headers: rails_bearer, as: :json

    assert_response :no_content
    assert_equal 1, reported.size
    entry = reported.sole
    assert_kind_of Sidecar::ErrorsController::SidecarError, entry[:error]
    assert_equal 200, entry[:error].message.length
    assert_equal long_message.first(200), entry[:error].message
    assert_equal true, entry[:handled]
    assert_equal :error, entry[:severity]
    assert_equal "claude_route_refused", entry[:context][:category]
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
  end

  # Every category the sidecar sends, read off its sources: a category added
  # there and not here would be refused, and its errors would never reach GlitchTip.
  def sidecar_categories
    sources = Dir[Rails.root.join("agent/**/*.{mjs,js}")].reject { it.include?("/node_modules/") || it.include?("/agent/test/") }
    sources.flat_map { File.read(it).scan(/\{ category: '([a-z_]+)'[ ,]/).flatten }.uniq.sort
  end

  test "every category the sidecar sends is reported, none refused" do
    reported = []
    subscriber = Struct.new(:events) do
      def report(error, handled:, severity:, context:, source: nil)
        events << context[:category]
      end
    end.new(reported)
    Rails.error.subscribe(subscriber)

    categories = sidecar_categories
    assert_operator categories.size, :>=, 17, "the scan found the sidecar's categories"
    assert_includes categories, "permission_check_failed"
    categories.each do |category|
      post "/agent/errors", params: { category: category, message: "sidecar: ERROR: #{category}" },
        headers: rails_bearer, as: :json
      assert_response :no_content, category
    end

    assert_equal categories, reported
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
  end

  test "an unknown category or blank message is refused with 422 and reported once, without its message" do
    reported = []
    subscriber = Struct.new(:events) do
      # Rails adds its own execution context (rails, controller); every other key is the report's.
      def report(error, context:, **) = events << [ error.class, error.message, context.except(:rails, :controller) ]
    end.new(reported)
    Rails.error.subscribe(subscriber)

    [
      [ { category: "made_up_category", message: "boom" }, "made_up_category" ],
      [ { category: nil, message: "boom" }, nil ],
      [ { category: 42, message: "boom" }, nil ],
      [ { category: "Not A Category; boom", message: "boom" }, nil ],
      [ { category: "claude_route_refused", message: "   " }, "claude_route_refused" ],
      [ { category: "claude_route_refused", message: nil }, "claude_route_refused" ],
      [ { category: "claude_route_refused", message: [ "nope" ] }, "claude_route_refused" ]
    ].each do |bad, category|
      post "/agent/errors", params: bad, headers: rails_bearer, as: :json
      assert_response :unprocessable_entity, bad.inspect
      assert_equal [ Sidecar::ErrorsController::SidecarError, "sidecar error report refused", { category: category } ], reported.pop, bad.inspect
    end

    assert_empty reported
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
  end

  test "only inside-host requests with RAILS_TOKEN are admitted" do
    post "/agent/errors", params: { category: "claude_route_refused", message: "boom" },
      headers: rails_bearer(SIDECAR_TOKEN), as: :json
    assert_response :unauthorized

    post "/agent/errors", params: { category: "claude_route_refused", message: "boom" },
      headers: rails_bearer.merge("X-Forwarded-For" => "203.0.113.9"), as: :json
    assert_response :not_found
  end

  # A failed model turn is one GlitchTip issue per category, class and status: a 429 and a 529 apart, two 529s
  # together. A report without them, or with them out of shape, groups by its category alone.
  test "an error report groups by its category, class and status, leaving out what is absent or out of shape" do
    with_sentry do |transport|
      [ [ "model_turn_failed", "rate_limit_error", 429 ], [ "model_turn_failed", "overloaded_error", 529 ],
        [ "model_turn_failed", "overloaded_error", 529 ], [ "model_turn_failed", "not a class", "529" ],
        [ "claude_route_refused", nil, nil ], [ "rails_invoke_failed", "ECONNREFUSED", nil ] ].each do |category, klass, status|
        post "/agent/errors", params: { category: category, message: "sidecar: ERROR: #{category} #{status}", class: klass, status: status }.compact,
          headers: rails_bearer, as: :json
        assert_response :no_content
      end

      assert_equal [ %w[sidecar_error model_turn_failed rate_limit_error 429], %w[sidecar_error model_turn_failed overloaded_error 529],
        %w[sidecar_error model_turn_failed overloaded_error 529], %w[sidecar_error model_turn_failed], %w[sidecar_error claude_route_refused],
        %w[sidecar_error rails_invoke_failed ECONNREFUSED] ],
        transport.events.map(&:fingerprint)
      assert_equal({ category: "model_turn_failed", class: "overloaded_error", status: 529 },
        transport.events.second.contexts.fetch("rails.error").slice(:category, :class, :status))
    end
  end

  # GlitchTip's events had no category tag, so its issues couldn't be searched by it. sentry-rails puts the
  # report's context in contexts["rails.error"] and makes tags only of context[:tags]; the grouping goes in both.
  test "an error report's category, class and status are GlitchTip tags, as text, and stay in its context" do
    with_sentry do |transport|
      [ [ "model_turn_failed", "overloaded_error", 529 ], [ "claude_route_refused", nil, nil ] ].each do |category, klass, status|
        post "/agent/errors", params: { category: category, message: "sidecar: ERROR: #{category}", class: klass, status: status }.compact,
          headers: rails_bearer, as: :json
        assert_response :no_content
      end

      tags = transport.events.map { it.tags.transform_keys(&:to_s).slice("category", "class", "status") }
      assert_equal [ { "category" => "model_turn_failed", "class" => "overloaded_error", "status" => "529" },
        { "category" => "claude_route_refused" } ], tags
      assert_equal [ true, true ], transport.events.map { it.tags.transform_keys(&:to_s)["handled"] }
      assert_equal({ category: "model_turn_failed", class: "overloaded_error", status: 529 },
        transport.events.first.contexts.fetch("rails.error").slice(:category, :class, :status))
      assert_not transport.events.first.contexts.fetch("rails.error").key?(:tags), "the tags leave the context, as sentry-rails takes them"
    end
  end

  private
    def with_sentry
      subscriber = nil
      Sentry.init do |sentry|
        sentry.dsn = "https://public@glitchtip.example.com/1"
        sentry.transport.transport_class = Sentry::DummyTransport
        sentry.background_worker_threads = 0
      end
      require "sentry/rails/error_subscriber"
      subscriber = Sentry::Rails::ErrorSubscriber.new
      Rails.error.subscribe(subscriber)
      yield Sentry.get_current_client.transport
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
      Sentry.close
    end
end
