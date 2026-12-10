require "application_system_test_case"

# Found on a live install: the static error pages in the sign-in page's
# faces and green, at a phone's width and a laptop's, with a way back to the
# front desk from each.
class ErrorPagesSystemTest < ApplicationSystemTestCase
  test "each error page loads Redaction and Atkinson, draws the green button, and leads back to the front desk" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      %w[ 404 422 500 ].each do |code|
        visit "/#{code}.html"

        loaded = page.evaluate_async_script(<<~JS)
          const done = arguments[arguments.length - 1]
          document.fonts.ready.then(() => done([ document.fonts.check('700 1em "Redaction"'), document.fonts.check('400 1em "Atkinson Hyperlegible Next"') ]))
        JS
        assert_equal [ true, true ], loaded, "#{code} at #{width}"
        assert_equal "rgb(31, 61, 47)", page.evaluate_script("getComputedStyle(document.querySelector('.button')).backgroundColor"), "#{code} at #{width}"
        assert_selector "a[href='/']", text: "Back to the front desk"
        assert_not_empty page.title
      end
    end
  end

  # Rechecked on a live install: the 404 read "isn't" with a straight apostrophe.
  test "the 404 says isn’t with a curly apostrophe" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit "/404.html"

      assert_selector "h1", text: /\AThis page isn’t on file\.\z/i
      assert_not page.has_text?("isn't", wait: 0)
    end
  end
end
