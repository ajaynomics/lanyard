ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require "tmpdir"
# Loaded before WebMock patches Net::HTTP: the sidecar's Unix socket client
# never leaves the machine, and its tests talk to a real local socket. (CI
# eager-loads it anyway; a local run would otherwise load it after.)
DurableAssistants::PiDurable::UnixHTTP
require "webmock/minitest"

# A test that needs the network is a test of someone else's uptime.
# Localhost is the Capybara server and a local chromedriver. Everything else
# leaving the machine is a leaked call: providers are injected rather than
# stubbed over HTTP where possible, so a forgotten injection lands on this door
# instead of posting to a real API.
WebMock.disable_net_connect!(allow_localhost: true)
# Every text a test sends meets voip.ms's own length rule (VoipmsTestHelper.too_long?), whatever stub answers it.
require_relative "test_helpers/voipms_test_helper"

# WebMock swaps Async::HTTP::Client for a stand-in with no connection pool,
# and a websocket needs one: the screen's link to the sidecar
# (PiDurable::Client#screen) died in its fiber with a NoMethodError, rather
# than failing as an unreachable sidecar does. A websocket gets the real
# client, and only to this machine.
require "async/websocket/client"
module LocalWebSockets
  def open(endpoint, **options)
    local = %w[localhost 127.0.0.1 ::1].include?(endpoint.hostname) || endpoint.endpoint.is_a?(IO::Endpoint::UNIXEndpoint)
    raise WebMock::NetConnectNotAllowedError.new(WebMock::RequestSignature.new(:get, endpoint.url.to_s)) unless local
    client = new(WebMock::HttpLibAdapters::AsyncHttpClientAdapter::OriginalAsyncHttpClient.new(endpoint, **options), mask: true)
    return client unless block_given?
    begin
      yield client
    ensure
      client.close
    end
  end
end
Async::WebSocket::Client.singleton_class.prepend(LocalWebSockets)

# Rails' parallel reporter receives completed tests only. Name tests in the
# workers too, so a stalled PostgreSQL run shows which tests never reported back.
if ENV["SCHEMA"] == "db/postgresql_ci_schema.rb"
  Minitest::Test.prepend(Module.new do
    def run
      warn "START #{self.class}##{name}"
      super
    end
  end)
end

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # Small or explicitly serial runs never call the fork hook.
    agent_computers = Dir.mktmpdir("computers")
    Rails.configuration.x.agent_computers = Pathname(agent_computers)
    parallelize_setup do |worker|
      Rails.configuration.x.agent_computers = Pathname(Dir.mktmpdir("computers-#{worker}", agent_computers))
    end
    Minitest.after_run { FileUtils.remove_entry(agent_computers) }

    # Rate limits start every test afresh.
    setup { [ ActionController::Base, ActionController::API ].each { it.cache_store.clear } }
    # As does Campfire's kept administrator session.
    setup { DurableAssistants::Campfire.forget_sessions }
    # And mail sent so far. Only mailer and integration tests clear it on their
    # own: a Clio test's alert, left behind, was the second mail a workspace
    # export test found after it in the same worker (PostgreSQL, seed 27930).
    setup { ActionMailer::Base.deliveries.clear }

    # Tests run with no cache (config/environments/test.rb). A test may swap in
    # a memory store for itself, but one left behind made later tests in its
    # worker read answers cached earlier: the context meter showed a model's
    # size the sidecar had just refused to give (compaction_test, run 12033).
    # The test that leaves one fails, by name, and the next starts uncached.
    NO_CACHE = ActiveSupport::Cache::NullStore
    teardown do
      next if Rails.cache.is_a?(NO_CACHE)
      Rails.cache = NO_CACHE.new
      flunk "#{self.class}##{name} left Rails.cache swapped; put it back in an ensure or teardown"
    end

    # A setting changed for one block, as a deploy's ENV would change it.
    def with_setting(service, key, value)
      settings = Rails.application.config.x.public_send(service)
      previous = settings[key]
      settings[key] = value
      yield
    ensure
      settings[key] = previous
    end

    # Inside a Kamal container, which names the service the office's
    # addresses come from (DurableAssistants.kamal_url).
    def with_kamal(container:, destination: nil, version: nil)
      names = { "KAMAL_CONTAINER_NAME" => container, "KAMAL_DESTINATION" => destination, "KAMAL_VERSION" => version }
      previous = names.keys.index_with { ENV[it] }
      names.each { |name, value| ENV[name] = value }
      yield
    ensure
      previous.each { |name, value| ENV[name] = value }
    end
  end
end

module OmniAuthTestHelper
  # Mirrors the provider's shape: the UserInfo payload lands in extra.raw_info, the ID token in credentials.
  def mock_ajent_auth(subject: "42", email: "operator@example.com", name: "Test Operator", email_verified: true,
                      issuer: Rails.application.config.x.oidc.issuer, id_token: nil)
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:ajent] = OmniAuth::AuthHash.new(
      provider: "ajent",
      uid: subject,
      info: { email: email, name: name },
      credentials: { id_token: id_token }.compact,
      extra: {
        raw_info: {
          "iss" => issuer,
          "sub" => subject,
          "email" => email,
          "name" => name,
          "email_verified" => email_verified
        }
      }
    )
  end

  # Someone the install already knows, in an ordinary workspace. `ordinary: false`
  # signs up someone new, whom sign-up puts in a self-serve one (Admission).
  def sign_in_via_ajent(ordinary: true, **options)
    mock_ajent_auth(**options)
    auth = OmniAuth.config.mock_auth[:ajent]
    User.find_or_create_by!(oidc_sub: auth.uid) { it.email = auth.info.email } if ordinary # tenancy-ok: the test's own person
    get "/auth/ajent/callback"
    follow_redirect! while response.redirect?
  end

  # A new person's sign-in stops at the username form (Authentication#start_session_for); this claims one and goes on.
  def claim_username(username = "operator")
    patch username_path, params: { user: { username: username } }
    follow_redirect! while response.redirect?
  end
end

class ActionDispatch::IntegrationTest
  include OmniAuthTestHelper

  # Home is the directory's cards; a test of the agents' threads as a list chooses it, as the person does, and it stays chosen.
  def choose_the_list
    get conversations_path(lens: "list")
  end

  # The live sign-in (Session) a browser's cookies name, or nil: `client` is this test's session or one it opened.
  def signed_in_session(client = self)
    cookie = client.cookies.to_hash.map { |name, value| "#{name}=#{value}" }.join("; ")
    Session.from(ActionDispatch::Request.new(Rails.application.env_config.merge("HTTP_COOKIE" => cookie)))
  end
end
