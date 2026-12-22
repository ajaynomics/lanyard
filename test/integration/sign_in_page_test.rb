require "test_helper"

# The front door (sessions/new) where the install wears the office's paperwork (APP__PAPERWORK_LOOK): light whatever
# the system says, in her words, with a way to sign up where the install has the card (APP__SIGN_UP_CARD). The public
# pages that share its layout are light too. Without the look, nothing changes.
class SignInPageTest < ActionDispatch::IntegrationTest
  OLD_LINE = "An office assistant for small businesses. Brief her like a new hire. She asks before anything new."

  test "in the paperwork look, she is at her desk, the old line is gone, and a new person can sign up" do
    in_paperwork do
      get sign_in_path

      assert_select "section.sign-in--door" do
        assert_select "h1", "Your assistant is at her desk."
        assert_select "p", "Sign in to see what she’s done, brief her, or hand her a new job."
        assert_select "p", "Sign in with your SSO account."
        assert_select "p", text: /Brief her like a new hire/, count: 0
        assert_select "div.sign-in__new", text: /New here\?/ do
          assert_select "form[action=?][method=post] button", ajent_auth_path, "Hire yours →"
        end
      end
      assert_no_match "—", response.body
    end
  end

  test "in the paperwork look, the front door and the public pages are light only" do
    in_paperwork do
      with_setting(:app, :legal_dir, "test/fixtures/files/legal") do
        [ sign_in_path, terms_path, privacy_path ].each do |path|
          get path
          assert_select "meta[name=theme-color]", 1, path
          assert_select "meta[name=theme-color][content=?]", "#faf6ee", 1, path
          assert_select "meta[name=color-scheme][content=light]", 1, path
        end
      end
    end
  end

  test "without the paperwork look, the front door is as it was" do
    with_setting(:app, :description, OLD_LINE) do
      get sign_in_path
      assert_select "h1", Brand.install.name
      assert_select "p", "#{OLD_LINE} Sign in with your SSO account."
      assert_select "meta[name=color-scheme]", 0
      assert_select "meta[name=theme-color]", 2
    end
  end

  private
    def in_paperwork(&)
      with_setting(:app, :paperwork_look, true) do
        with_setting(:app, :sign_up_card, true) do
          with_setting(:app, :description, OLD_LINE, &)
        end
      end
    end
end
