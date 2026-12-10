require "application_system_test_case"

# The front door is dark whatever the system's setting (sign_in.css). The mark
# as an image followed the system's setting in Safari, not the page's, so a
# light system drew it dark green on near-black: it is drawn inline, in the
# door's cream, in every browser.
class SignInMarkTest < ApplicationSystemTestCase
  test "the approved mark on the dark front door is cream, whatever the system says" do
    with_setting(:app, :icon, "ak") do
      visit "/sign_in"

      assert_selector ".sign-in--door svg.sign-in__mark"
      assert_equal [ "rgb(250, 246, 238)" ], evaluate_script("[...document.querySelectorAll('.sign-in__mark path')].map(p => getComputedStyle(p).fill)").uniq
    end
  end
end
