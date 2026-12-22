require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A self-serve owner's Channels become How to
# reach her, in her words. No Always Bcc and no CalDAV sign-in; those
# routes refuse her too.
# An ordinary owner's Channels are as they were.
class SelfServeHowToReachHerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.update!(name: "Rosa", phone_number: "6475550123",
      caldav_username: "rosa@agents.example", caldav_password: "synthetic-dav-password-1", mailbox_created_at: Time.current)
    @workspace = @agent.workspace
  end

  teardown do
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
  end

  test "a self-serve owner's How to reach her: its heading and intro, her address, number and Add to your phone" do
    @workspace.update!(self_serve: true)
    get agent_channels_path(@agent)

    assert_response :success
    assert_select "h1", text: "How to reach her"
    assert_select "title", text: /\AHow to reach her · Rosa/
    assert_select "p.muted", text: "Her email address, phone number and calendar."
    assert_select "section[aria-labelledby=channel_email] .ui-row__value", text: @agent.email_address
    assert_select "#phone_number", /\(647\) 555-0123/
    assert_select "#phone_calendar h2", text: "Add to your phone"
  end

  test "a self-serve owner's How to reach her subtitle lists only the sections shown" do
    @workspace.update!(self_serve: true)
    remove_voipms_settings

    get agent_channels_path(@agent)

    assert_response :success
    assert_select "p.muted", text: "Her email address and calendar."
  end

  test "a self-serve How to reach her omits the subtitle when none of its sections are shown" do
    @workspace.update!(self_serve: true)
    remove_email_settings
    remove_voipms_settings
    sam = create_user(name: "Sam Rivera", email: "sam@example.com")
    @workspace.memberships.create!(user: sam, role: "member")
    with_setting(:access, :emails, [ sam.email ]) do
      sign_in_via_ajent(subject: sam.oidc_sub, email: sam.email, name: sam.name)
      get agent_channels_path(@agent)
    end

    assert_response :success
    assert_select "p.muted", count: 0
  end

  test "an agent on a Telnyx pool number, with no voip.ms on the install, keeps her number and How to reach her" do
    @workspace.update!(self_serve: true)
    remove_email_settings
    remove_voipms_settings
    sam = create_user(name: "Sam Rivera", email: "sam@example.com")
    @workspace.memberships.create!(user: sam, role: "member")
    with_setting(:telnyx, :api_key, "SyntheticTelnyxKeyForTests") do
      with_setting(:telnyx, :pool, [ "6475550123" ]) do
        assert @agent.texts?, "she texts from her Telnyx number"
        with_setting(:access, :emails, [ sam.email ]) do
          sign_in_via_ajent(subject: sam.oidc_sub, email: sam.email, name: sam.name)
          # Concourse alone would open Channels (SettingsHelper#channels?): off, so the phone decides.
          with_setting(:concourse, :origin, nil) { get agent_channels_path(@agent) }
        end
      end
    end

    assert_response :success
    assert_select "p.muted", text: "Her phone number."
    assert_select "#phone_number", /\(647\) 555-0123/
    assert_select ".settings__empty", count: 0
  end

  test "with no carrier, neither the install's nor a Telnyx key, her number and How to reach her stay hidden" do
    @workspace.update!(self_serve: true)
    remove_email_settings
    remove_voipms_settings
    sam = create_user(name: "Sam Rivera", email: "sam@example.com")
    @workspace.memberships.create!(user: sam, role: "member")
    with_setting(:telnyx, :pool, [ "6475550123" ]) do
      with_setting(:access, :emails, [ sam.email ]) do
        sign_in_via_ajent(subject: sam.oidc_sub, email: sam.email, name: sam.name)
        with_setting(:concourse, :origin, nil) { get agent_channels_path(@agent) }
      end
    end

    assert_response :success
    assert_select "#phone_number", count: 0
    assert_select ".settings__empty", text: /This install has no channels set up/
  end

  test "a self-serve owner's email line in the approved words, with no Always Bcc" do
    @workspace.update!(self_serve: true)
    get agent_channels_path(@agent)

    assert_select "section[aria-labelledby=channel_email] .ui-group__help", text: "Mail to this address reaches her. Her replies to you don’t need your yes. Other mail she sends waits for it, unless you told her “Always” for that person."
    assert_no_match(/Bcc/, response.body)
    assert_select "#sending_hours", count: 0
  end

  test "a self-serve owner's calendar: Subscribe and Reset link with their lines, and no CalDAV sign-in" do
    @workspace.update!(self_serve: true)
    get agent_channels_path(@agent)

    assert_select "#phone_calendar .ui-row__label", text: "Her calendar on your phone, read only."
    assert_select "#phone_calendar a", text: "Subscribe"
    assert_select "#phone_calendar button", text: "Reset link"
    assert_select "#phone_calendar .ui-group__help", text: "Makes a new link. The old one stops working."
    assert_no_match(/CalDAV URL|Show password once|rosa@agents\.example/, response.body)
    assert_select "#phone_calendar", text: /Username/, count: 0
  end

  test "a self-serve owner can't show her calendar's password by hand" do
    @workspace.update!(self_serve: true)

    post agent_calendar_password_path(@agent)
    assert_response :not_found
    assert_not_includes response.body, "synthetic-dav-password-1"
    assert_nil @agent.reload.caldav_password_revealed_at
  end

  test "an ordinary owner's Channels keep the old words and the CalDAV sign-in" do
    get agent_channels_path(@agent)

    assert_select "h1", text: "Channels"
    assert_select "title", text: /\AChannels · Rosa/
    assert_select "p.muted", text: "How people and other agents reach Rosa, besides you here."
    assert_select "section[aria-labelledby=channel_email] .ui-group__help", text: /\AMail to this address reaches Rosa\. Sending mail asks you first/
    assert_select "#phone_calendar", text: /CalDAV URL/
    assert_select "#phone_calendar", text: /Username\s*rosa@agents\.example/
    assert_select "#phone_calendar button", text: "Show password once"
    assert_select "#phone_calendar .ui-row__label", text: "Read only"
    assert_select "#phone_calendar .ui-group__help", count: 0
    assert_select "#sending_hours", count: 0

    post agent_calendar_password_path(@agent)
    assert_response :success
    assert_includes response.body, "synthetic-dav-password-1"
  end
end
