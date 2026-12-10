require "test_helper"
require_relative "../test_helpers/email_test_helper"

# Settings, You: the street address given signing up (SignUp), shown and
# changed there. Saved, it sets her time zone and her assistant's
# (User#take_address_time_zone); her assistant's number stays hers.
class SettingsAddressTest < ActionDispatch::IntegrationTest
  include EmailTestHelper
  HINT = "For a Canadian address, this also sets your time zone. If you change it, Robin keeps her number."

  setup do
    install_email_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @starter = @user.starter
    @starter.update_columns(name: "Robin", phone_number: "4165550123")
    @user.update!(address: "1 Yonge St, Toronto ON M5E 1W7")
    @user.take_address_time_zone
  end
  teardown { remove_email_settings }

  test "You shows her street address, labelled as on the sign-up card, with what changing it does" do
    get settings_account_path

    assert_select "label[for=user_address]", "Your street address"
    assert_select "input#user_address[name='user[address]'][value=?][autocomplete=street-address][aria-describedby=user_address_help]",
      "1 Yonge St, Toronto ON M5E 1W7"
    assert_select "#user_address_help", HINT
    words = css_select("#user_address_form").text + css_select("#user_address_help").text
    assert_no_match(/\b(agents?|AI|models?|tools?|install|threads?|tokens?)\b/i, words)
  end

  test "a self-serve owner's name hint says her assistant's name, from the record" do
    @starter.workspace.update!(self_serve: true)
    get settings_account_path

    assert_select "#user_name_help", "The name Robin uses for you. Your email comes from your #{DurableAssistants::Oidc.label} account; change it there."
  end

  test "Lanyard keeps its name hint" do
    get settings_account_path

    assert_select "#user_name_help", "What this app calls you. Your email comes from your #{DurableAssistants::Oidc.label} account; change it there."
  end

  test "a new address saves, sets her time zone from it, and her number is unchanged" do
    assert_equal "Eastern Time (US & Canada)", @user.reload.browser_time_zone

    patch settings_account_path, params: { user: { address: "  100 Granville St,  Vancouver BC V6C 1T2 " } }
    assert_redirected_to settings_account_path
    follow_redirect!
    assert_select ".flash__message", "Saved. Your time zone is now Pacific time. Not right? Change it in Robin."

    @user.reload
    assert_equal "100 Granville St, Vancouver BC V6C 1T2", @user.address
    assert_equal "Pacific Time (Canada)", @user.browser_time_zone
    assert_equal "Pacific Time (Canada)", @starter.reload.time_zone
    assert_equal "4165550123", @starter.phone_number
    assert_select "input#user_address[value=?]", "100 Granville St, Vancouver BC V6C 1T2"
  end

  # The notice names the zone her assistant's page shows, in its Time zone field, in words.
  test "the saved notice's zone is the one her assistant's page shows" do
    patch settings_account_path, params: { user: { address: "100 Granville St, Vancouver BC V6C 1T2" } }
    follow_redirect!
    notice = css_select(".flash__message").sole.text

    get agent_page_path(@starter)
    shown = css_select("select[name='agent[time_zone]'] option[selected]").sole["value"]
    assert_equal "Pacific Time (Canada)", shown
    assert_equal "Saved. Your time zone is now Pacific time. Not right? Change it in Robin.", notice
  end

  # A self-serve owner's settings list her assistant's page by her name, with Her time zone on it (settings/_nav).
  test "for a self-serve owner, the notice sends her to her assistant's page, under Her time zone" do
    @starter.workspace.update!(self_serve: true)
    patch settings_account_path, params: { user: { address: "1 Main St, Iqaluit, NU X0A 0H0" } }
    follow_redirect!
    assert_select ".flash__message", "Saved. Your time zone is now Eastern time. Not right? Change it in “Robin”, under “Her time zone”."
  end

  # The notice's words name what is on the page it sends her to: its name in her settings, and the Time zone field.
  test "for a self-serve owner, the headings the notice names are on the page it sends her to" do
    @starter.workspace.update!(self_serve: true)
    patch settings_account_path, params: { user: { address: "1 Main St, Iqaluit, NU X0A 0H0" } }
    follow_redirect!
    headings = css_select(".flash__message").sole.text.scan(/“([^”]+)”/).flatten
    assert_equal 2, headings.size, "the page, then the Time zone field"
    page, field = headings

    get agent_page_path(@starter)
    assert_select "a[href=?]", agent_page_path(@starter), text: page
    assert_select "label[for=agent_time_zone]", field
  end

  # An address naming no Canadian province or postal code places nothing
  # (PhoneNumberOrder::Place.address_time_zone): the zone she had stays, and the notice claims none.
  test "an address that names no zone saves, keeps her time zone, and says only Saved" do
    patch settings_account_path, params: { user: { address: "12 Main Street" } }
    follow_redirect!
    assert_select ".flash__message", "Saved."

    assert_equal "12 Main Street", @user.reload.address
    assert_equal "Eastern Time (US & Canada)", @user.browser_time_zone
    assert_equal "4165550123", @starter.reload.phone_number
  end

  test "an address over the sign-up card's limit is refused, and the one she had is kept" do
    patch settings_account_path, params: { user: { address: "x" * (SignUp::ADDRESS_LIMIT + 1) } }
    assert_response :unprocessable_entity
    assert_equal "1 Yonge St, Toronto ON M5E 1W7", @user.reload.address
  end

  test "her name still saves as it did, without a time zone notice" do
    patch settings_account_path, params: { user: { name: "Marco" } }
    assert_redirected_to settings_account_path
    assert_nil flash[:notice]
    assert_equal "Eastern Time (US & Canada)", @user.reload.browser_time_zone
  end
end
