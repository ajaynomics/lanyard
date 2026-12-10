require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Ask #5: the owner opens the secure form her assistant texted or emailed,
# with no sign-in of her own, and types a sign-in, a security question and
# its answer, and attaches a file. All of it is saved for the assistant and
# none of it is shown back.
class SecureFormsTest < ApplicationSystemTestCase
  include AgentTestHelper
  include PassboltTestHelper

  ANSWER = "otter-quay-9034-answer"

  setup do
    install_fake_passbolt(password: "")
    owner = create_user
    @conversation = create_conversation(owner.agents.sole)
    invocation = @conversation.invocations.create!(task_id: "7", call_id: "toolu_1", tool_name: "ask_outside_for_sign_in",
      arguments: { "name" => "LifeLabs", "site" => "https://my.lifelabs.com/login" }, digest: "d", state: "running")
    @link, @token = SignInLink.issue!(invocation, entry_id: nil, name: "LifeLabs", address: "https://my.lifelabs.com/login")
    @file = Tempfile.new([ "requisition", ".pdf" ]).tap { it.write("%PDF-1.4 requisition"); it.flush }
  end

  teardown do
    @file&.close!
    remove_fake_passbolt
  end

  test "the owner fills the secure form with a sign-in, a security answer and a file, and nothing is shown back" do
    visit sign_in_link_path(@token)
    assert_text "Save a sign-in for LifeLabs"

    fill_in "Username or email", with: "maya@example.com"
    fill_in "Password", with: "harbour-lantern-5521"
    fill_in "sign_in[answers][0][question]", with: "Name of your first pet?"
    fill_in "sign_in[answers][0][answer]", with: ANSWER
    attach_file "Files (optional)", @file.path
    click_on "Save"

    assert_text "Saved"
    assert_no_text ANSWER
    assert_no_text "harbour-lantern-5521"
    assert_equal "filled", @link.reload.outcome
    assert_equal [ File.basename(@file.path) ], @link.files.map { it["name"] }
    assert_match ANSWER, passbolt_calls.lines.grep(/\ASAVE INPUT/).sole

    visit sign_in_link_path(@token)
    assert_text "already been used"
  end
end
