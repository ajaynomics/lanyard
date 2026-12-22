# Generates the install sheet (public/screenshots/*.png) and README walkthrough
# (docs/images/walkthrough-*.png) screenshots inside RAILS_ENV=test.
# Run with `RAILS_ENV=test bin/rails screenshots` (or `screenshots:install` / `screenshots:readme`).
module ScreenshotsTask
  SIDECAR = "http://127.0.0.1:9".freeze
  SIDECAR_TOKEN = "synthetic-sidecar-token-0123".freeze
  RAILS_TOKEN = "synthetic-rails-token-456789".freeze
  CHROMEDRIVER = %w[ /usr/bin/chromedriver /usr/local/bin/chromedriver ].freeze
  CHROME = %w[
    /opt/chrome-for-testing/chrome-linux64/chrome
    /usr/bin/chromium
    /usr/bin/chromium-browser
    /usr/bin/google-chrome
    /usr/bin/google-chrome-stable
  ].freeze

  INSTALL_SHOTS = { "wide" => [ 1280, 800 ], "narrow" => [ 390, 844 ] }.freeze
  README_SIZE = [ 1280, 800 ].freeze
  README_OPENED = { 2 => "Ran bash", 3 => "Ran add routine", 4 => "Ran concourse send" }.freeze
  SURVEY = "https://data.example.org/street-trees.csv".freeze
  INSTRUCTIONS = <<~MARKDOWN.freeze
    You are Ada Park, chief of staff to Sam.

    - Find public data, fetch it on your computer and check it before you report.
    - Say where every number came from.
    - Keep summaries short: the answer first, then the detail.
  MARKDOWN

  SETTLE_JS = <<~JS
    const done = arguments[0]
    document.fonts.ready
      .then(() => Promise.allSettled(
        document.getAnimations({ subtree: true })
          .filter(animation => animation.timeline === document.timeline && animation.playState === "running")
          .map(animation => animation.finished)
      ))
      .then(() => done(true))
      .catch(error => done(String(error)))
  JS

  module_function

  def ensure_test_env!
    abort "Run with RAILS_ENV=test: RAILS_ENV=test bin/rails screenshots" unless Rails.env.test?
  end

  def wait_for_settled(session)
    result = session.evaluate_async_script(SETTLE_JS)
    raise "Screenshot page did not settle: #{result.inspect}" unless result == true
  end

  def install!
    with_screenshot_session do |session|
      stub_sidecar
      user, agent, conversation = setup_install_data(session)
      begin
        INSTALL_SHOTS.each do |form_factor, (width, height)|
          path = Rails.public_path.join("screenshots/#{form_factor}.png")
          shoot(session, path, width:, height:) do
            session.visit Rails.application.routes.url_helpers.conversation_path(conversation)
            raise "Expected message text missing on #{path}" unless session.has_text?("Booked: Salt & Pine")
          end
        end
      ensure
        cleanup_user(user)
      end
    end
  end

  def readme!
    with_screenshot_session do |session|
      with_mail_settings do
        stub_sidecar(models_unavailable: true)
        user, agent, conversation = setup_readme_data(session)
        begin
          start = 2.hours.ago
          shoot_readme(session, 1, user, agent, conversation)
          append_computer_work(conversation, start)
          shoot_readme(session, 2, user, agent, conversation)
          append_email_and_routine(conversation, start)
          shoot_readme(session, 3, user, agent, conversation)
          append_agent_delegation(conversation, start)
          shoot_readme(session, 4, user, agent, conversation)
        ensure
          cleanup_user(user)
        end
      end
    end
  end

  def with_screenshot_session
    require "capybara"
    require "selenium-webdriver"
    require "webmock"

    register_driver_and_server
    WebMock.enable!
    WebMock.disable_net_connect!(allow_localhost: true)

    x = Rails.application.config.x
    saved_pi_durable = x.pi_durable
    saved_app_url = x.app[:url]
    saved_wait_time = Capybara.default_max_wait_time
    saved_test_mode = OmniAuth.config.test_mode
    saved_mock_auth = OmniAuth.config.mock_auth[:ajent]

    x.pi_durable = x.pi_durable.to_h.merge(sidecar_url: SIDECAR, sidecar_token: SIDECAR_TOKEN, rails_token: RAILS_TOKEN)
    Capybara.default_max_wait_time = 10
    session = Capybara::Session.new(:screenshots_chrome, Rails.application)
    x.app[:url] = session.server.base_url

    yield session
  ensure
    session&.quit
    WebMock.reset! if defined?(WebMock)
    OmniAuth.config.mock_auth[:ajent] = saved_mock_auth if defined?(OmniAuth)
    OmniAuth.config.test_mode = saved_test_mode if defined?(OmniAuth) && !saved_test_mode.nil?
    Capybara.default_max_wait_time = saved_wait_time if defined?(Capybara) && saved_wait_time
    if defined?(Rails) && saved_pi_durable
      Rails.application.config.x.pi_durable = saved_pi_durable
      Rails.application.config.x.app[:url] = saved_app_url
    end
  end

  def register_driver_and_server
    unless Capybara.servers.key?(:falcon)
      Capybara.register_server :falcon do |app, port, host|
        require "rackup/handler/falcon"
        Rackup::Handler::Falcon.run(app, Host: host, Port: port)
      end
      Capybara.server = :falcon
    end

    return if Capybara.drivers.key?(:screenshots_chrome)

    Selenium::WebDriver::Chrome::Service.driver_path = find_executable("CHROMEDRIVER_PATH", CHROMEDRIVER)
    chrome_bin = find_executable("CHROME_BIN", CHROME)

    Capybara.register_driver :screenshots_chrome do |app|
      options = Selenium::WebDriver::Chrome::Options.new
      options.binary = chrome_bin
      options.add_argument("--headless=new")
      options.add_argument("--no-sandbox")
      options.add_argument("--window-size=1400,1400")
      options.add_argument("--force-prefers-reduced-motion")
      Capybara::Selenium::Driver.new(app, browser: :chrome, options:, timeout: 30)
    end
  end

  def find_executable(env_key, fallbacks)
    candidates = ENV[env_key].to_s.empty? ? fallbacks : [ ENV[env_key] ]
    candidates.find { |path| File.executable?(path) } or
      raise "No executable found for #{env_key}; tried: #{candidates.join(', ')}"
  end

  def with_mail_settings
    settings = Rails.application.config.x.mail
    previous = settings.dup
    settings.merge!(
      domain: "example.org",
      smtp_address: "smtp.agents.example",
      imap_address: "imap.agents.example",
      imap_port: 993,
      imap_user_name: "catchall",
      imap_password: "synthetic"
    )
    yield
  ensure
    Rails.application.config.x.mail.replace(previous) if previous
  end

  def stub_sidecar(models_unavailable: false)
    if models_unavailable
      WebMock::API.stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    end
    WebMock::API.stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    WebMock::API.stub_request(:get, %r{#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
  end

  def sign_in_mock(session, subject:, email:, name:)
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:ajent] = OmniAuth::AuthHash.new(
      provider: "ajent",
      uid: subject,
      info: { email:, name: },
      extra: {
        raw_info: {
          "iss" => Rails.application.config.x.oidc.issuer,
          "sub" => subject,
          "email" => email,
          "name" => name,
          "email_verified" => true
        }
      }
    )
    session.visit "/auth/ajent/callback"
    User.find_by!(oidc_sub: subject) # tenancy-ok: synthetic screenshot sign-in cleaned up in ensure
  end

  def create_agent_conversation(agent, durable_id: "12")
    if agent.conversation.durable_id
      agent = agent.workspace.agents.create!(agent.attributes.slice(*%w[ user_id name instructions model thinking_level time_zone tool_names capabilities ]))
    end
    agent.conversation.tap { it.update!(durable_id:, request_id: "r-#{durable_id}") }
  end

  def setup_install_data(session)
    cleanup_user(User.find_by(oidc_sub: "42")) # tenancy-ok: clean prior synthetic user if interrupted
    user = sign_in_mock(session, subject: "42", email: "operator@example.com", name: "Test Operator")
    agent = user.agents.sole
    Agent.where(id: agent.id).update_all(name: "Dinner planner") # tenancy-ok: single synthetic screenshot agent
    agent.reload
    conversation = create_agent_conversation(agent)
    researcher = user.personal_workspace.agents.create!(user:, name: "Researcher", instructions: "Research.", model: agent.model)
    create_agent_conversation(researcher, durable_id: "13").messages.create!(
      entry_key: "1", entry_id: 1, role: "assistant",
      content: "Found three papers on tide pools; the second is the one you want.", created_at: 1.day.ago
    )
    start = 3.hours.ago
    [
      [ "user", "Can you find a dinner spot for Friday?", start ],
      [ "user", "Somewhere near the office, for four.", start + 10.seconds ],
      [ "assistant", "Two places near the office have a table for four on Friday:\n\n1. **Salt & Pine** at 7:30\n2. **Harbour Room** at 8:00", start + 1.minute ],
      [ "assistant", "Shall I book the first?", start + 70.seconds ],
      [ "user", "Yes please, Salt & Pine.", start + 2.hours ],
      [ "assistant", "Booked: Salt & Pine, Friday at 7:30, for four. The confirmation is in your email.", start + 2.hours + 1.minute ]
    ].each.with_index(1) do |(role, content, at), index|
      conversation.messages.create!(entry_key: index.to_s, entry_id: index, role:, content:, created_at: at)
    end
    [ user, agent, conversation ]
  end

  def setup_readme_data(session)
    cleanup_user(User.find_by(oidc_sub: "sam")) # tenancy-ok: clean prior synthetic user if interrupted
    user = sign_in_mock(session, subject: "sam", email: "sam@example.com", name: "Sam")
    helper = user.agents.sole
    Agent.where(id: helper.id).update_all(name: "Grace Moreno", email_name: "grace") # tenancy-ok: single synthetic screenshot agent
    helper.reload
    helper.update!(model: "anthropic/claude-sonnet-5-5", title: "Research Assistant")
    create_agent_conversation(helper, durable_id: "30").tap do
      it.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "The reading list for Thursday is ready: three papers, with notes.", created_at: 1.day.ago)
      it.update_columns(last_message_at: 1.day.ago, listed_at: 1.day.ago)
    end
    agent = user.personal_workspace.agents.create!(
      user:, name: "Ada Park", email_name: "ada", title: "Chief of Staff",
      model: "anthropic/claude-sonnet-5-5", instructions: INSTRUCTIONS
    )
    conversation = create_agent_conversation(agent, durable_id: "31")
    [ user, agent, conversation ]
  end

  def append_message(conversation, role, content, at, **attributes)
    entry = conversation.messages.maximum(:entry_id).to_i + 1
    conversation.messages.create!(entry_key: entry.to_s, entry_id: entry, role:, content:, created_at: at, **attributes)
    conversation.update_columns(last_message_at: at, listed_at: at)
  end

  def append_computer_work(conversation, start)
    append_message(conversation, "user", "Could you download the street tree survey from data.example.org and tell me which species are most common?", start)
    calls = [
      [ "b1", "curl -sSLO #{SURVEY} && wc -l street-trees.csv", "4812 street-trees.csv", start + 20.seconds ],
      [ "b2", "tail -n +2 street-trees.csv | cut -d, -f3 | sort | uniq -c | sort -rn | head -5",
        "    912 London plane\n    640 Red maple\n    518 Honey locust\n    401 Little-leaf linden\n    377 Pin oak", start + 40.seconds ]
    ]
    calls.each do |id, command, output, at|
      call = { "id" => id, "name" => "bash", "arguments" => { "command" => command } }
      append_message(conversation, "assistant", "", at, tool_calls: [ call ])
      append_message(conversation, "toolResult", output, at + 5.seconds, tool_name: "bash", tool_call_id: id)
    end
    append_message(conversation, "assistant", "The survey lists 4,811 trees. The most common are **London plane** (912), **red maple** (640) and **honey locust** (518).", start + 1.minute)
  end

  def append_email_and_routine(conversation, start)
    append_message(conversation, "user", "Thanks. Email me that, and send me a fresh count every weekday at 8am.", start + 30.minutes)
    append_ledger(conversation, start + 31.minutes,
      [ "e1", "send_email", { "to" => [ "sam@example.com" ], "subject" => "Street trees: the most common species",
          "body" => "London plane 912, red maple 640, honey locust 518, little-leaf linden 401, pin oak 377." },
        { "sent" => [ "sam@example.com" ], "messageId" => "<summary-1@example.org>" } ],
      [ "r1", "add_routine", { "schedule" => "every weekday at 8am",
          "prompt" => "Download #{SURVEY} again, count the species and email Sam the top five." },
        { "id" => 1, "schedule" => "every weekday at 8am", "nextRun" => "2026-11-10T08:00:00Z" } ])
    append_message(conversation, "assistant", "Sent to sam@example.com. Every weekday at 8am I'll count them again and email you.", start + 32.minutes)
  end

  def append_agent_delegation(conversation, start)
    append_message(conversation, "user", "Can you ask demo/noor to check the counts?", start + 50.minutes)
    append_ledger(conversation, start + 51.minutes,
      [ "s1", "concourse_send", { "to" => "demo/noor", "text" => "Could you check my species counts for #{SURVEY}?" },
        { "taskId" => "task-7", "state" => "TASK_STATE_SUBMITTED", "note" => "Sent. The answer will come to you as a new message." } ])
    append_message(conversation, "user", Conversation.received("Checked: 4,811 rows, and your counts match mine.",
      from: "demo/noor, task task-7, which you sent", via: "Concourse mail", answer: "It is settled: TASK_STATE_COMPLETED."), start + 58.minutes)
    append_message(conversation, "assistant", "demo/noor checked the counts, and they match.", start + 59.minutes)
  end

  def append_ledger(conversation, at, *calls)
    append_message(conversation, "assistant", "", at,
      tool_calls: calls.map { |id, name, arguments, _| { "id" => id, "name" => name, "arguments" => arguments } })
    calls.each do |id, name, arguments, result|
      conversation.invocations.create!(task_id: "7", call_id: id, tool_name: name, arguments:, result:, state: "succeeded",
        digest: Invocation.digest_for(conversation, task_id: "7", call_id: id, tool: name, arguments:))
      append_message(conversation, "toolResult", result.to_json, at + 5.seconds, tool_name: name, tool_call_id: id)
    end
  end

  def shoot_readme(session, frame, _user, agent, conversation)
    path = Rails.root.join("docs/images/walkthrough-#{frame}.png")
    shoot(session, path, width: README_SIZE[0], height: README_SIZE[1], mobile: false) do
      if frame == 1
        session.visit Rails.application.routes.url_helpers.agent_path(agent)
        raise "Expected Ada Park heading missing on frame 1" unless session.has_selector?("h1", text: "Ada Park")
      else
        session.visit Rails.application.routes.url_helpers.conversation_path(conversation)
        expected = conversation.messages.where(role: "assistant").last.content.delete("*")
        raise "Expected message missing on frame #{frame}" unless session.has_text?(expected)
        session.execute_script(<<~JS, README_OPENED.fetch(frame))
          const traces = [ ...document.querySelectorAll('#messages details.ui-trace') ]
          traces.findLast(it => it.querySelector('summary').textContent.trim() === arguments[0]).open = true
          document.querySelector('#messages').lastElementChild.scrollIntoView({ block: 'end' })
        JS
      end
    end
  end

  def shoot(session, path, width:, height:, mobile: width < 600)
    session.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width:, height:, deviceScaleFactor: 1, mobile:)
    session.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [ { name: "prefers-color-scheme", value: "light" } ])
    yield
    raise "Unexpected flash or alert on #{path}" unless session.has_no_selector?(".flash, [role=alert]")
    session.execute_script("document.documentElement.style.setProperty('--brand', 'oklch(0.34 0 0)'); document.documentElement.style.setProperty('--ring', 'oklch(0.55 0 0)'); document.activeElement.blur()")
    wait_for_settled(session)
    path.dirname.mkpath
    session.save_screenshot(path.to_s)
  ensure
    session.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
    session.driver.browser.execute_cdp("Emulation.setEmulatedMedia", features: [])
  end

  def cleanup_user(user)
    return unless user

    workspaces = user.owned_workspaces.to_a
    workspaces.each(&:destroy!)
    user.reload.destroy!
  end
end

desc "Take the install sheet and README walkthrough screenshots"
task screenshots: %w[ screenshots:install screenshots:readme ]

namespace :screenshots do
  desc "Take the install sheet screenshots into public/screenshots/*.png"
  task install: :environment do
    ScreenshotsTask.ensure_test_env!
    ScreenshotsTask.install!
  end

  desc "Take the README walkthrough screenshots into docs/images/walkthrough-*.png"
  task readme: :environment do
    ScreenshotsTask.ensure_test_env!
    ScreenshotsTask.readme!
  end
end
