require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# An invitation waiting for an install admin (Workspace#invite on a closed
# install) stays a card in Settings > Invitations, where Approve is. Each
# admin is told by email, one line and the link there; no card is texted.
class InvitationWaitingMailTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  ADMIN_MOBILE = "6045550188"
  NEWCOMER = "newcomer@example.test"
  ADMINS = %w[ operator@example.test second-admin@example.test ].freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    @forms = stub_voipms
    # An admin who could be texted, were cards texted: a confirmed phone, from an agent with a number.
    @admin = create_user(name: "Operator", email: "operator@example.test")
    @admin.agents.sole.update!(phone_number: "6475550123")
    ApprovalPhone.create!(user: @admin, agent: @admin.agents.sole, number: ADMIN_MOBILE, confirmed_at: Time.current)

    sign_in_via_ajent(subject: "sub-owner", email: "owner@example.test", name: "Owner")
    post workspaces_path, params: { workspace: { name: "Household" } }
    @workspace = Workspace.find_by!(name: "Household") # tenancy-ok: the workspace this test made
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "an invitation waiting for the admins emails each admitted admin the way to Settings, and texts no one" do
    invitation = invite_on_a_closed_install

    assert invitation.awaiting_approval?
    assert_empty @forms, "no text, nor anything asked of voip.ms"
    mails = ActionMailer::Base.deliveries
    # second-admin@ is listed as an admin but not let in (Admission.admin?), so is told nothing.
    assert_equal [ [ "operator@example.test" ] ], mails.map(&:to)
    mails.each do |mail|
      assert_equal "Approve Owner’s invitation to Household", mail.subject
      settings = Rails.application.routes.url_helpers.settings_invitations_url(**ActionMailer::Base.default_url_options)
      assert_equal "UTF-8", mail.charset, "the curly apostrophe arrives as itself"
      assert_equal "Owner invited #{NEWCOMER} to Household. They can’t join until an admin approves it. Approve it in Settings:\n#{settings}",
        mail.body.decoded.force_encoding(mail.charset).strip
    end
  end

  test "an invitation approved as it is made tells no admin" do
    # The same admins, named here, on an open install (no list of who signs in).
    with_setting(:access, :admins, ADMINS) do
      with_setting(:access, :emails, []) do
        perform_enqueued_jobs { post workspace_invitations_path(@workspace), params: { invitation: { email: NEWCOMER } } }
      end
    end

    assert_not Workspace::Invitation.sole.awaiting_approval?, "an open install approves it"
    assert_empty ActionMailer::Base.deliveries.flat_map(&:to) & ADMINS
    assert_empty @forms
  end

  private
    # Only listed people sign in, so the owner's invitation waits for an admin.
    def invite_on_a_closed_install
      with_setting(:access, :admins, ADMINS) do
        with_setting(:access, :emails, %w[ operator@example.test owner@example.test ]) do
          perform_enqueued_jobs { post workspace_invitations_path(@workspace), params: { invitation: { email: NEWCOMER } } }
        end
      end
      Workspace::Invitation.sole
    end
end
