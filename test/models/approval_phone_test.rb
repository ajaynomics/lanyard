require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

class ApprovalPhoneTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  setup do
    install_voipms_settings
    @user = create_user
    @agent = @user.agents.sole
    @agent.update_column(:phone_number, "4165550123")
  end
  teardown { remove_voipms_settings }

  test "asking texts a six-digit code from the agent's own number; the queue holds neither number nor code" do
    forms = stub_voipms
    assert ApprovalPhone.ask(@user, "+1 (604) 555-0199", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    assert_equal "6045550199", phone.number
    assert_match(/\A\d{6}\z/, phone.code)
    refute phone.confirmed?

    job = enqueued_jobs.find { it["job_class"] == "ApprovalPhoneCodeJob" }
    refute_includes job.inspect, phone.number
    refute_includes job.inspect, phone.code

    perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
    assert_equal [ [ "4165550123", "6045550199" ] ], forms.map { it.values_at("did", "dst") }.uniq
    assert_equal phone.code_text, texts_in(forms).sole
    with_setting(:app, :name, "Example") do
      assert_equal "Example: #{@agent.name} here. Your code is #{phone.code}. Don't share it.", phone.code_text
    end
  end

  # The box agreeing to texts is optional: unticked, the cell is kept and confirmed, and she is texted
  # nothing but its code. Ticked is kept as when, for the texting registration.
  test "a ticked box keeps when she agreed; unticked or unnamed keeps none, and the cell is saved either way" do
    freeze_time do
      assert ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
      assert_equal Time.current, @user.reload.approval_phone.texts_agreed_at
      assert @user.approval_phone.texts_agreed?
    end

    [ false, nil, "0" ].each do |unticked|
      assert ApprovalPhone.ask(@user, "6045550188", agent: @agent, text_consent: unticked), "the cell is kept: #{unticked.inspect}"
      assert_equal "6045550188", @user.reload.approval_phone.number
      assert_nil @user.approval_phone.texts_agreed_at, "a new number unticked agrees to nothing: #{unticked.inspect}"
      assert_not @user.approval_phone.texts_agreed?
    end
  end

  test "a new code to the same number keeps her agreement; a new number needs it again" do
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    agreed = @user.reload.approval_phone.texts_agreed_at

    ApprovalPhone.ask(@user, "604-555-0199", agent: @agent, text_consent: false)
    assert_equal agreed, @user.reload.approval_phone.texts_agreed_at

    ApprovalPhone.ask(@user, "6045550188", agent: @agent, text_consent: false)
    assert_nil @user.reload.approval_phone.texts_agreed_at
  end

  # As the tests and a console make one: a time given outright is kept; ask, hold and give never give one.
  test "a phone made with its agreement already given keeps it" do
    agreed = 1.day.ago.change(usec: 0)
    phone = ApprovalPhone.create!(user: @user, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: agreed)
    assert_equal agreed, phone.reload.texts_agreed_at
  end

  test "ask, hold and give each need the box named: leaving it out is an error, never an agreement" do
    @agent.update_column(:phone_number, nil)
    %i[ ask hold give ].each do |way|
      assert_raises(ArgumentError) { ApprovalPhone.public_send(way, @user, "6045550199", agent: @agent) }
    end
    assert_nil @user.reload.approval_phone
  end

  # Two parts sent a second apart reached a phone out of order (Voipms::PART_GAP).
  # The install's name leads every code text, so it is the longest a brand's name may be.
  test "the code goes as one text within one SMS, whatever the agent is called" do
    forms = stub_voipms
    @agent.update_column(:name, "A" * 200)
    with_setting(:app, :name, "B" * Workspace::APP_NAME_LIMIT) do
      ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
    end
    text = forms.sole["message"]
    assert DurableAssistants::Voipms.sms?(text), text
    assert text.start_with?("#{"B" * Workspace::APP_NAME_LIMIT}: Your code is "), "without her name, past one SMS"
    assert_includes text, " code is #{@user.reload.approval_phone.code}."
  end

  # The approved words for 10DLC: the install's name first, then hers where it fits one SMS of GSM-7 (160), and the
  # autofill line on https. Off https, or where the autofill line would take it past one SMS, the same words
  # without that line; never other words.
  test "the code text names the install and her, with the autofill line, in the approved words, GSM-7 and within one SMS" do
    @agent.update_column(:name, "Robin")
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    phone.code = "123456"

    with_setting(:app, :name, "Acorn") do
      with_setting(:app, :url, "https://acn.test") do
        assert_equal "Acorn: Robin here. Your code is 123456. Don't share it.\n\n@acn.test #123456", phone.code_text
        assert DurableAssistants::Voipms.sms?(phone.code_text)
        assert_match %r{\A[A-Za-z0-9 .,:'@#\n-]+\z}, phone.code_text, "GSM-7, straight apostrophe"
      end
      # The longest name the card takes still fits.
      phone.agent.update_column(:name, "R" * SignUp::AGENT_NAME_LIMIT)
      with_setting(:app, :url, "https://acn.test") do
        assert_equal "Acorn: #{"R" * SignUp::AGENT_NAME_LIMIT} here. Your code is 123456. Don't share it.\n\n@acn.test #123456", phone.code_text
        assert DurableAssistants::Voipms.sms?(phone.code_text)
      end
      # A name outside GSM-7 makes the text UCS-2, 70 to an SMS: without it.
      phone.agent.update_column(:name, "Zoë Žák")
      with_setting(:app, :url, "https://acn.test") do
        assert_equal "Acorn: Your code is 123456. Don't share it.\n\n@acn.test #123456", phone.code_text
      end
      phone.agent.update_column(:name, "Robin")
      with_setting(:app, :url, "http://localhost:3000") do
        assert_equal "Acorn: Robin here. Your code is 123456. Don't share it.", phone.code_text, "no autofill line off https"
      end
      with_setting(:app, :url, "https://#{"b" * 200}.example.com") do
        assert_equal "Acorn: Robin here. Your code is 123456. Don't share it.", phone.code_text, "an autofill line past one SMS is left out"
      end
    end
  end

  test "a number that isn't a 10-digit Canadian or US one is refused, and nothing is texted" do
    assert_no_enqueued_jobs(only: ApprovalPhoneCodeJob) { refute ApprovalPhone.ask(@user, "12345", agent: @agent, text_consent: true) }
    assert_nil @user.reload.approval_phone
    assert_equal [ "should be a 10-digit Canadian or US cell number" ], ApprovalPhone.new(number: "12345").tap(&:validate).errors.messages_for(:number)
    assert_equal "Use a 10-digit Canadian or US cell number.", ApprovalPhone.refusal("12345")
    assert_equal "Use a 10-digit Canadian or US cell number.", ApprovalPhone.refusal("")
  end

  # Texts reach only US and Canadian cells (Agent::US_CA_AREA_CODES): Jamaica's 876 is +1 but not one, and +65 9234 5678
  # is ten digits in Alabama's 659 once its +65 is gone.
  test "a cell outside the US and Canada, +1 or another country's, is refused, says where to ask, and nothing is texted or held" do
    refusal = "We can text only US and Canadian cells for now. To ask about yours, write to help@office.example."
    with_setting(:app, :support_address, "help@office.example") do
      [ "+1 876 555 0100", "(876) 555-0100", "+65 9234 5678", "+65 9123 4567", "+44 20 7946 0958" ].each do |number|
        assert_no_enqueued_jobs(only: [ ApprovalPhoneCodeJob, PhoneNumberOrderJob ]) do
          refute ApprovalPhone.ask(@user, number, agent: @agent, text_consent: false), number
          refute ApprovalPhone.hold(@user, number, agent: @agent, text_consent: false), number
        end
        assert_nil @user.reload.approval_phone, number
        assert_includes ApprovalPhone.new(number: number).tap(&:validate).errors.messages_for(:number), refusal, number
        assert_equal refusal, ApprovalPhone.refusal(number), number
      end
    end
  end

  test "a cell in Canada, the mainland US or a US territory is taken, and its code texted" do
    { "(416) 555-0100" => "4165550100", "+1 415 555 0100" => "4155550100", "202-555-0100" => "2025550100",
      "+1 (787) 555-0100" => "7875550100", "340 555 0100" => "3405550100" }.each do |number, digits|
      assert ApprovalPhone.ask(@user, number, agent: @agent, text_consent: false), number
      assert_equal digits, @user.reload.approval_phone.number
      assert_nil ApprovalPhone.refusal(number), number
    end
  end

  # Rows kept from before the rule are not touched: a code for one is still confirmed.
  test "a phone kept from before with a number outside the US and Canada is still confirmed by its code" do
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: false)
    phone = @user.reload.approval_phone
    phone.update_column(:number, "8765550100")
    assert phone.reload.confirm(phone.code)
    assert phone.reload.confirmed?
  end

  test "the right code within ten minutes confirms it; three wrong ones, or a late one, never do" do
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    refute phone.confirm(wrong(phone.code))
    assert phone.confirm(phone.code)
    assert phone.reload.confirmed?
    assert_nil phone.code

    ApprovalPhone.ask(@user, "6045550198", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    code = phone.code
    3.times { phone.confirm(wrong(code)) }
    refute phone.confirm(code), "three wrong codes end it"

    ApprovalPhone.ask(@user, "6045550197", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    travel ApprovalPhone::CODE_LASTS + 1.second
    refute phone.confirm(phone.code)
  end

  test "a number someone else has confirmed is confirmed for another person too: one person, one phone; a number, several people" do
    other = create_user(name: "Other")
    other_agent = other.agents.sole
    other_agent.update_column(:phone_number, "4165550124")
    ApprovalPhone.ask(other, "6045550199", agent: other_agent, text_consent: true)
    assert other.approval_phone.then { it.confirm(it.code) }

    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone
    assert phone.confirm(phone.code)
    assert_equal [ other, @user ].map(&:id).sort, ApprovalPhone.confirmed.where(number: "6045550199").pluck(:user_id).sort # tenancy-ok: both rows of one number
  end

  test "the person a cell names in a workspace is its one member who confirmed it: nil for two members on one cell, never the first" do
    workspace = @agent.workspace
    ApprovalPhone.create!(user: @user, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    assert_equal @user, ApprovalPhone.person_in(workspace, "6045550199")

    sam = create_user(name: "Sam").tap { workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: sam, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    assert_nil ApprovalPhone.person_in(workspace, "6045550199")
  end

  test "looking a cell up in a workspace never writes it to the log: a member's, a shared one or a stranger's" do
    workspace = @agent.workspace
    ApprovalPhone.create!(user: @user, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    sam = create_user(name: "Sam").tap { workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: sam, agent: @agent, number: "2895550188", confirmed_at: Time.current)
    kim = create_user(name: "Kim").tap { workspace.memberships.create!(user: it, role: "member") }

    log = logged do
      assert_equal @user, ApprovalPhone.person_in(workspace, "+1 (604) 555-0199")
      assert_equal [ @user ], ApprovalPhone.confirmed_in(workspace, "6045550199").map(&:user)
      assert_nil ApprovalPhone.person_in(workspace, "7785550166")
      ApprovalPhone.create!(user: kim, agent: @agent, number: "2895550188", confirmed_at: Time.current)
      assert_nil ApprovalPhone.person_in(workspace, "2895550188"), "two members on one cell: neither"
    end

    assert_match "SELECT", log, "the lookups were logged at all"
    [ "6045550199", "7785550166" ].each { assert_not_includes log, it }
  end

  test "a code texted from the cell given confirms it, and neither that cell nor a stranger's is written to the log" do
    stub_voipms
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    phone = @user.reload.approval_phone

    log = logged do
      assert_not ApprovalPhone.confirm_by_text(@agent, from: "+17785550166", body: "My code is #{phone.code_to_text}")
      assert ApprovalPhone.confirm_by_text(@agent, from: "+16045550199", body: "My code is #{phone.code_to_text}")
    end

    assert phone.reload.confirmed?
    assert_match "SELECT", log, "the lookups were logged at all"
    [ "6045550199", "7785550166" ].each { assert_not_includes log, it }
  end

  private
    def wrong(code) = format("%06d", (code.to_i + 1) % 1_000_000)

    # What the debug log keeps while the block runs, SQL included.
    def logged
      output = StringIO.new
      previous = [ Rails.logger, ActiveRecord::Base.logger ]
      Rails.logger = ActiveRecord::Base.logger = ActiveSupport::Logger.new(output).tap { it.level = :debug }
      yield
      output.string
    ensure
      Rails.logger, ActiveRecord::Base.logger = previous
    end
end
