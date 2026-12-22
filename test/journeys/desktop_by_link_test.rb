require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# Journey 4, desktop by link: an agent working with its owner by text needs
# them at its desktop (a sign-in or step only they can do). It is told to text
# one screen link unasked and wait; opening the texted link signs the owner in,
# shows the agent's screen (sidecar faked at its HTTP edge), and once they are
# done the agent carries on and texts back the result. A foreign, stale or
# tampered link shows nothing.
class DesktopByLinkJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup do
    start_journey
    @owner.update!(username: "owner")
    # The agent's computer is on, as it is once a task has used its browser.
    @agent.create_computer!(provider: "sprites", state: "on")
    @computer_lookups = []
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/computer}).to_return { |request|
      @computer_lookups << URI.decode_www_form(URI(request.uri).query.to_s).to_h
      { status: 200, headers: { "Content-Type" => "application/json" }, body: { waking: "cold" }.to_json }
    }
  end
  teardown { end_journey }

  test "needing the owner at its desktop, the agent texts one screen link, opening it shows the screen, and once done it carries on and texts the result" do
    asked = owner_texts("Renew my parking permit on the city portal")
    told = @submissions.last.dig("definition", "instructions").to_s
    assert_operator told.scan("screen_link").size, :>, 1,
      "told to send its screen link unasked when it needs the owner at its desktop, not only when asked"

    agent_calls("screen_link", {})
    run_ends(asked, "I need you for one step on the site. Please sign in on my desktop.")

    texted_link = texted_screen_link
    assert_includes texts_to_owner, Conversation::AnswerBack.screen_line
    assert_operator texted_link.length, :<=, 160, "one SMS"

    # Tapping the link unauthenticated signs no one in; signing in as the owner lands on the screen.
    link_path = URI("https://#{texted_link}").path
    reset!
    get link_path
    assert_redirected_to sign_in_path, "a link alone signs no one in"

    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)
    assert_equal conversation_screen_path(@conversation), path
    assert_response :success
    assert_select "[data-controller=screen] [data-screen-target=display]"
    assert_select "[data-screen-target=status]", text: "Waking up, this can take a minute"
    assert_equal 1, @computer_lookups.size, "opening the screen queries the sidecar HTTP edge"
    assert_equal @agent.computer.name, @computer_lookups.sole["computer"]
    assert_equal @owner.id.to_s, @computer_lookups.sole["actorId"]
    assert_equal @agent.id.to_s, @computer_lookups.sole["workspaceId"]

    # Once the owner finishes at the screen and texts back, the agent carries on and texts the result.
    reset!
    texts_before = texts_to_owner.size
    submissions_before = @submissions.size
    done = owner_texts("Done, I signed in.")
    assert_equal submissions_before + 1, @submissions.size, "the follow-up text reached the agent's thread"
    assert_includes thread_words.last, "Done, I signed in."

    run_ends(done, "Your parking permit is renewed. Confirmation #4821.")
    assert_equal [ "Your parking permit is renewed. Confirmation #4821." ], texts_to_owner.drop(texts_before),
      "once done, the agent carries on and texts the result"
  end

  test "someone else opening the screen link sees nothing and never reaches the computer" do
    asked = owner_texts("Renew my parking permit on the city portal")
    agent_calls("screen_link", {})
    run_ends(asked, "Please sign in on my desktop.")
    link_path = URI("https://#{texted_screen_link}").path

    other = create_user(name: "Other", email: "other@example.test")
    other.update!(username: "other")
    reset!
    sign_in_via_ajent(subject: other.oidc_sub, email: other.email, name: other.name)

    get link_path
    assert_response :not_found
    assert_select "[data-controller=screen]", count: 0
    assert_select "h1", text: /owner/i

    get conversation_screen_path(@conversation)
    assert_response :not_found
    assert_select "[data-controller=screen]", count: 0
    assert_empty @computer_lookups, "another person never reaches the sidecar's screen edge"
  end

  test "a stale or tampered screen link shows nothing, even to the owner" do
    asked = owner_texts("Renew my parking permit on the city portal")
    agent_calls("screen_link", {})
    run_ends(asked, "Please sign in on my desktop.")
    link_path = URI("https://#{texted_screen_link}").path

    reset!
    sign_in_via_ajent(subject: @owner.oidc_sub, email: @owner.email, name: @owner.name)

    get link_path.sub(/.\z/) { it == "a" ? "b" : "a" }
    assert_response :not_found
    assert_select "[data-controller=screen]", count: 0

    travel Tool::ScreenLink::LASTS + 1.second
    get link_path
    assert_response :not_found
    assert_select "[data-controller=screen]", count: 0
    assert_empty @computer_lookups, "a stale or tampered link never reaches the sidecar's screen edge"
  end

  private
    def texted_screen_link
      links = texts_to_owner.select { it.match?(%r{\A[^/\s]+/s/[0-9A-Za-z-]+\z}) }
      assert_equal 1, links.size, "one text carries the screen link: #{texts_to_owner.inspect}"
      links.sole
    end
end
