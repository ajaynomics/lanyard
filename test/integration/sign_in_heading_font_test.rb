require "test_helper"

# The front door's heading in the paperwork look is Redaction. tokens.css sets the paperwork H1's face from
# --font-heading in a rule outside any layer, which beats any rule inside one (sign_in.css's @layer app), so the door
# sets Redaction through that token on its body, not on the h1 itself.
class SignInHeadingFontTest < ActionDispatch::IntegrationTest
  STYLESHEETS = Rails.root.join("app/assets/stylesheets")

  test "in the paperwork look, the door's h1 takes Redaction through the token the unlayered heading rule reads" do
    tokens = STYLESHEETS.join("tokens.css").read
    assert_match(/^:root\.paperwork h1 \{ font-family: var\(--font-heading\)/, tokens)

    sign_in = STYLESHEETS.join("sign_in.css").read
    selector = sign_in[/^\s*(:root\.paperwork body[^{]*)\{[^}]*--font-heading:\s*"Redaction"/, 1]
    assert selector, "sign_in.css sets --font-heading to Redaction on the paperwork body"
    assert_includes selector, ":has(.sign-in--door)"

    with_setting(:app, :paperwork_look, true) do
      get sign_in_path
    end

    assert_select "html.paperwork"
    assert_select "link[rel=stylesheet][href*='sign_in']"
    assert_select "body section.sign-in--door h1", "Your assistant is at her desk."
  end
end
