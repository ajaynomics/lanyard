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
    assert ApprovalPhone.ask(@user, "+1 (604) 555-0199", agent: @agent)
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
      assert_equal "#{@agent.name} here. Your localhost code is #{phone.code}. Don't share it.", phone.code_text
    end
  end

  # Two parts sent a second apart reached a phone out of order (Voipms::PART_GAP).
  test "the code goes as one text within one SMS, whatever the install or agent is called" do
    forms = stub_voipms
    @agent.update_column(:name, "A" * 200)
    with_setting(:app, :name, "B" * 200) do
      ApprovalPhone.ask(@user, "6045550199", agent: @agent)
      perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
    end
    text = forms.sole["message"]
    assert_operator text.length, :<=, DurableAssistants::Voipms::SMS_LIMIT
    assert_includes text, " code is #{@user.reload.approval_phone.code}."
  end

  test "the code text says who it's from and what it is for, with the autofill line for the page it is typed on, GSM-7 and within one SMS" do
    @agent.update_column(:name, "Robin")
    ApprovalPhone.ask(@user, "6045550199", agent: @agent)
    phone = @user.reload.approval_phone
    phone.code = "482913"

    with_setting(:app, :url, "https://a.to") do
      assert_equal "Robin here. Your a.to code is 482913. Don't share it.\n\n@a.to #482913", phone.code_text
    end
    # With her name, 75 characters: past one SMS, so without it.
    with_setting(:app, :url, "https://x.test") do
      assert_equal "Your x.test code is 482913. Don't share it.\n\n@x.test #482913", phone.code_text
      assert_operator phone.code_text.length, :<=, DurableAssistants::Voipms::SMS_LIMIT
    end
    with_setting(:app, :url, "http://localhost:3000") do
      assert_equal "Robin here. Your localhost code is 482913. Don't share it.", phone.code_text, "no autofill line off https"
    end
    # Without her name still 76 characters with the autofill line: as before, the short text.
    with_setting(:app, :url, "https://lanyard.example.com") do
      assert_equal "Your sign-up code: 482913. Don't share it.", phone.code_text
    end
    with_setting(:app, :url, "https://#{"b" * 200}.example.com") do
      assert_operator phone.code_text.length, :<=, DurableAssistants::Voipms::SMS_LIMIT
      assert_includes phone.code_text, "482913"
    end
    assert_match %r{\A[A-Za-z0-9 .,:'@#\n-]+\z}, phone.code_text, "GSM-7, straight apostrophe"
    assert_no_match(/Didn't ask for it/, phone.code_text)
  end

  test "a number that isn't a 10-digit Canadian or US one is refused, and nothing is texted" do
    assert_no_enqueued_jobs(only: ApprovalPhoneCodeJob) { refute ApprovalPhone.ask(@user, "12345", agent: @agent) }
    assert_nil @user.reload.approval_phone
  end

  test "the right code within ten minutes confirms it; three wrong ones, or a late one, never do" do
    ApprovalPhone.ask(@user, "6045550199", agent: @agent)
    phone = @user.reload.approval_phone
    refute phone.confirm(wrong(phone.code))
    assert phone.confirm(phone.code)
    assert phone.reload.confirmed?
    assert_nil phone.code

    ApprovalPhone.ask(@user, "6045550198", agent: @agent)
    phone = @user.reload.approval_phone
    code = phone.code
    3.times { phone.confirm(wrong(code)) }
    refute phone.confirm(code), "three wrong codes end it"

    ApprovalPhone.ask(@user, "6045550197", agent: @agent)
    phone = @user.reload.approval_phone
    travel ApprovalPhone::CODE_LASTS + 1.second
    refute phone.confirm(phone.code)
  end

  test "a number someone else has confirmed is confirmed for another person too: one person, one phone; a number, several people" do
    other = create_user(name: "Other")
    ApprovalPhone.ask(other, "6045550199", agent: other.agents.sole)
    other.approval_phone.then { it.confirm(it.code) }

    ApprovalPhone.ask(@user, "6045550199", agent: @agent)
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

  private
    def wrong(code) = format("%06d", (code.to_i + 1) % 1_000_000)
end
