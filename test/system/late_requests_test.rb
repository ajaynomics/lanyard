require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A test's last requests are answered before WebMock forgets its stubs and what
# was asked, so none counts against the next test (conversation_test's paused
# refusal, seed 10597). Waiting for them can itself fail, after Capybara's 60
# seconds; WebMock still forgets, or this test's stubs answer the next one.
class LateRequestsTest < ApplicationSystemTestCase
  test "when waiting for a test's last requests fails, WebMock still forgets its stubs and requests" do
    waiting = Class.new(ApplicationSystemTestCase) do
      def self.name = "WaitingTest"

      test "asks the sidecar" do
        stub_request(:get, "http://127.0.0.1:9/v1/models").to_return(body: "{}")
        Net::HTTP.get(URI("http://127.0.0.1:9/v1/models"))
      end
    end
    Minitest::Runnable.runnables.delete(waiting)

    server, calls = Capybara.current_session.server, 0
    server.define_singleton_method(:wait_for_pending_requests) do
      (calls += 1) == 1 ? raise("Requests did not finish in 60 seconds") : super()
    end
    result = begin
      waiting.new("test_asks_the_sidecar").run
    ensure
      server.singleton_class.remove_method(:wait_for_pending_requests)
    end

    assert_equal [ "Requests did not finish in 60 seconds" ], result.failures.map { it.error.message }
    assert_empty WebMock::StubRegistry.instance.request_stubs
    assert_empty WebMock::RequestRegistry.instance.requested_signatures.hash.keys.select { it.uri.port == 9 }
  end

  test "a send the page starts as its test ends never reaches the sidecar after WebMock forgets" do
    sending = Class.new(ApplicationSystemTestCase) do
      include AgentTestHelper
      def self.name = "SendingTest"

      test "sends late" do
        install_sidecar_settings
        mock_ajent_auth
        visit "/auth/ajent/callback"
        conversation = create_conversation(User.find_by!(oidc_sub: "42").agents.sole, durable_id: "13") # tenancy-ok: the person it signed in
        stub_request(:get, %r{\A#{AgentTestHelper::SIDECAR}/v1/conversations/13(?:/entries)?(?:\?|\z)})
          .to_return(body: { status: "idle", failure: nil, pendingInputs: [], entries: [], cursor: nil, more: false }.to_json)
        stub_request(:post, "#{AgentTestHelper::SIDECAR}/v1/conversations/13/submissions").to_return(status: 202, body: { id: 1 }.to_json)
        visit conversation_path(conversation)
        assert_selector "#composer textarea"
        page.execute_script(<<~JS)
          window.__sendLate = () => {
            const form = document.querySelector("#composer"), data = new FormData(form)
            data.set(form.querySelector("textarea").name, "Late")
            return fetch(form.action, { method: "POST", body: data, headers: { Accept: "text/vnd.turbo-stream.html" } })
          }
        JS
      end

      teardown do
        remove_sidecar_settings
        OmniAuth.config.mock_auth[:ajent] = nil
      end
    end
    Minitest::Runnable.runnables.delete(sending)

    # Trigger the page's send right after WebMock forgets: if teardown has not
    # already left the page, this request reaches Rails and WebMock after reset.
    reset = WebMock.method(:reset!)
    WebMock.define_singleton_method(:reset!) do
      reset.call
      Capybara.current_session.evaluate_async_script(<<~JS)
        const done = arguments[0]
        if (window.__sendLate) window.__sendLate().finally(() => done(true))
        else done(true)
      JS
    end
    result = begin
      sending.new("test_sends_late").run
    ensure
      WebMock.define_singleton_method(:reset!, reset)
    end

    assert_empty result.failures.map(&:message)
    assert_empty WebMock::RequestRegistry.instance.requested_signatures.hash.keys.select { it.method == :post && it.uri.port == 9 }
  end
end
