require "application_system_test_case"

# Ask #20: an install admin finds All assistants in Settings, opens another
# workspace's assistant, says why, and reads its thread and status. An
# ordinary person has no such place. At a phone's width and a laptop's.
class AdminAgentsSystemTest < ApplicationSystemTestCase
  setup do
    sign_in_via_ajent
    User.find_or_create_by!(oidc_sub: "sub-bob") { it.email = "bob@example.com" } # tenancy-ok: the test's other person
    bob = User.sign_in!(sub: "sub-bob", email: "bob@example.com", name: "Bob")
    bob.start_agent("Bob's helper") if bob.agents.none?
    @agent = bob.agents.sole
    @agent.conversation.messages.create!(entry_key: "m1", entry_id: 1, role: "user", content: "Book my dentist")
    @agent.conversation.messages.create!(entry_key: "m2", entry_id: 2, role: "assistant", content: "Booked for Tuesday.")
  end

  test "an admin opens another workspace's assistant after saying why, and the opening is listed" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)

      with_setting(:access, :admins, [ "operator@example.com" ]) do
        visit settings_path
        click_on "All assistants"
        assert_selector "h1", text: "All assistants"
        click_link @agent.name, href: admin_agent_path(@agent) # the admin's own is an Assistant too

        assert_field "Why are you opening it?"
        assert_no_text "Book my dentist"
        fill_in "Why are you opening it?", with: "Bob says it stopped answering (#{width})"
        click_on "Open"

        assert_selector "#admin_agent_thread", text: "Book my dentist"
        assert_selector "#admin_agent_thread", text: "Booked for Tuesday."
        assert_selector "#admin_agent_status", text: "Idle"
        assert_selector "#admin_agent_views", text: "Bob says it stopped answering (#{width})"
      end
    end
  end

  test "an ordinary person has no All assistants" do
    with_setting(:access, :admins, []) do
      visit settings_path
      assert_no_link "All assistants"
      visit admin_agents_path
      assert_no_selector "h1", text: "All assistants"
    end
  end
end
