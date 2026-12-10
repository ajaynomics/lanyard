require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Quote marks as a class. An email's words use curly ’ “ ”; a text's stay
# straight, so it goes as one plain GSM-7 SMS (Voipms.gsm7?), where ’ “ ” are
# not. Only the words a person reads count: ERB tags, HTML tags with their
# attributes, and script and style are taken out first, so Ruby and HTML never
# trip it.
class QuoteMarksTest < ActiveSupport::TestCase
  MAIL_VIEWS = Dir[Rails.root.join("app/views/{*_mailer/**/*,layouts/mailer.*}")].select { File.file?(it) }.freeze
  # What a screen shows: every HTML view but an email's. Curly for everyone, Lanyard too.
  SCREEN_VIEWS = (Dir[Rails.root.join("app/views/**/*.{html,turbo_stream}.erb")] - MAIL_VIEWS).freeze

  # Every text a person is sent by SMS, as the code keeps it.
  TEXTS = [
    *Agent::Welcome.constants.map { Agent::Welcome.const_get(it) }.grep(String),
    *Agent::IncomingText::STOPPED.values,
    *Agent::IncomingText::HELPED.values,
    I18n.t("own_plan.text"),
    Conversation::Failure::COMPUTERS_FULL.fetch(:text)
  ].freeze

  TAG = /<[a-zA-Z\/!](?:[^"'>]|"[^"]*"|'[^']*')*>/m

  test "every email template's words use curly quote marks" do
    assert_not_empty MAIL_VIEWS
    assert_empty straight_in(MAIL_VIEWS), "Straight quote marks in an email's words"
  end

  test "every screen's words use curly quote marks" do
    assert_not_empty SCREEN_VIEWS
    assert_empty straight_in(SCREEN_VIEWS), "Straight quote marks in a screen's words"
  end

  test "every text stays straight, for one plain GSM-7 SMS" do
    assert_not_empty TEXTS
    assert_empty TEXTS.grep(/[’“”‘]/), "Curly quote marks in a text"
  end

  private
    # "file:line: words" for each line of a template whose words have a straight ' or ".
    def straight_in(files)
      files.sort.flat_map do |file|
        words(File.read(file)).each_line.with_index(1).filter_map do |line, number|
          "#{file.delete_prefix("#{Rails.root}/")}:#{number}: #{line.strip}" if line.match?(/['"]/)
        end
      end
    end

    # The template with ERB, script and style, the home page's handwritten notes (plain ASCII: Nanum Pen has no curly
    # marks), and HTML tags blanked, line numbers kept.
    def words(source)
      blank = ->(match) { "\n" * match.count("\n") }
      source.gsub(/<(\w+)[^>]*\bhome-hand\b[^>]*>.*?<\/\1>/m, &blank).gsub(/<%.*?%>/m, &blank).gsub(/<(script|style)\b.*?<\/\1>/m, &blank).gsub(TAG, &blank)
    end
end

# The same class over what is rendered, so words built in Ruby count too: in a view's ERB, a model's
# or Rails' own error messages, and the no-plan email. Only visible text: attributes, code, script and
# style, and the home page's handwritten notes are left out.
class QuoteMarksRenderedTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  STRAIGHT = /['"]/

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
  end

  teardown { remove_sidecar_settings }

  test "the no-plan email, built in Ruby, uses curly quote marks; its text stays straight" do
    @agent.update!(email_name: "robin")
    words = Conversation::Failure.plan_needed(@agent)
    mail = AgentMailer.message_from(@agent, to: [ "owner@example.com" ], subject: words[:subject], body: words[:email])

    assert_no_match STRAIGHT, mail.text_part.decoded.gsub(%r{https?://\S+}, "")
    assert_no_match(/[’“”]/, words[:text])
  end

  test "a self-serve owner's pages show curly quote marks, words built in Ruby too" do
    @workspace.update!(self_serve: true)

    [ root_path, settings_account_path, settings_notifications_path, workspace_path(@workspace), agent_page_path(@agent),
      edit_username_path ].each { assert_curly_on it }
  end

  test "a Lanyard owner's pages show curly quote marks, words built in Ruby too" do
    [ root_path, settings_account_path, workspace_path(@workspace), agent_page_path(@agent), agent_computer_path(@agent),
      agent_permissions_path(@agent), connectors_path ].each { assert_curly_on it }
  end

  test "a form re-rendered with a blank name says so with curly quote marks" do
    patch username_path, params: { user: { username: "maya" }, agent: { name: "  " } }

    assert_response :unprocessable_entity
    assert_select ".field__error", "Your assistant’s name can’t be blank"
    assert_no_match STRAIGHT, visible_text
  end

  # A flash a controller sets, on the page it sends her to. The approval text's own "doesn't match" stays straight.
  test "a controller's flash shows curly quote marks, and the text's own words stay straight" do
    install_voipms_settings
    texts = stub_voipms
    @agent.update_column(:phone_number, "4165550123")
    perform_enqueued_jobs { post settings_approval_phone_path, params: { approval_phone: { number: "(604) 555-0199" } } }
    code = @agent.user.reload.approval_phone.code

    patch settings_approval_phone_path, params: { approval_phone: { code: format("%06d", (code.to_i + 1) % 1_000_000) } }
    follow_redirect!

    assert_select ".flash__message", "That code doesn’t match, or it’s expired."
    assert_no_match STRAIGHT, visible_text
    assert_no_match(/[’“”]/, texts_in(texts).join(" "))
  ensure
    remove_voipms_settings
  end

  private
    def assert_curly_on(path)
      get path
      assert_response :success
      assert_no_match STRAIGHT, visible_text, "Straight quote marks on #{path}"
    end

    # What a person reads: the body's text, without code, script, style or the handwritten notes, nor the time zones'
    # names as Rails lists them (Nuku'alofa's mark is the place's own).
    def visible_text
      body = Nokogiri::HTML(response.body).at("body")
      body.css("script, style, template, code, pre, kbd, samp, .home-hand, select[name$='time_zone]'] option").each(&:remove)
      body.text.squish
    end
end
