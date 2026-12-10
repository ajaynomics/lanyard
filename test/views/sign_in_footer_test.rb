require "test_helper"

# The sign-in page's footer links the install's prices only where it has its
# own site (config/routes/site.rb, SessionsHelper#site_pages?).
class SignInFooterTest < ActionView::TestCase
  helper SessionsHelper

  test "without it, no Pricing link" do
    render_without_site

    assert_select "footer.sign-in__footer"
    assert_select "a", text: "Pricing", count: 0
  end

  test "without it, legal pages switched on still link no Terms or Privacy" do
    with_setting(:app, :legal_pages, true) { render_without_site }

    assert_select "footer.sign-in__footer"
    assert_select "a", text: /Terms|Privacy/, count: 0
  end

  private
    def render_without_site
      with_routing do |set|
        set.draw do
          get "sign_in", to: "sessions#new", as: :sign_in
          post "auth/ajent", as: :ajent_auth, to: ->(_env) { [ 404, {}, [] ] }
          resource :native_sign_in, only: %i[ new create ]
          resource :development_session, only: :create
        end
        render template: "sessions/new"
      end
    end
end
