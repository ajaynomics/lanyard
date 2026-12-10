require "test_helper"

# Found on a live install: the static error pages (public/404, 422, 500)
# wore Bricolage, Inter and an orange button, not the sign-in page's faces and
# green, and had no icon. They are served without Rails's asset pipeline, so
# their faces are copies under public/fonts of the app's own.
class ErrorPagesTest < ActionDispatch::IntegrationTest
  PAGES = %w[ 404 422 500 ].freeze
  FONTS = %w[ redaction-bold atkinson-hyperlegible-next-var ].freeze

  PAGES.each do |code|
    test "#{code}.html wears the sign-in page's faces, its green button and the icons, under a title" do
      page = Nokogiri::HTML(Rails.public_path.join("#{code}.html").read)
      style = page.at_css("style").text

      assert page.at_css("head title").text.present?
      assert_includes style, %(@font-face { font-family: "Redaction"; src: url("/fonts/redaction-bold.woff2"))
      assert_includes style, %(@font-face { font-family: "Atkinson Hyperlegible Next"; src: url("/fonts/atkinson-hyperlegible-next-var.woff2"))
      assert_match(/body \{[^}]*"Atkinson Hyperlegible Next"/, style)
      assert_match(/h1 \{[^}]*"Redaction"/, style)
      assert_match(/\.button \{[^}]*background: #1f3d2f;/, style)
      assert_no_match(/Bricolage|Inter\b|bricolage|inter-latin/, style)

      # The install's own icon, as the app's pages link it (layouts/application), never a file under /brand.
      assert_equal %w[ /favicon.ico /icons/favicon.svg ], page.css("link[rel=icon]").map { it["href"] }
      assert_equal "/apple-touch-icon.png", page.at_css("link[rel=apple-touch-icon]")["href"]
      assert_empty page.css("link[href^='/brand/']")
    end
  end

  test "422 and 500 lead back to the front desk" do
    %w[ 422 500 ].each do |code|
      page = Nokogiri::HTML(Rails.public_path.join("#{code}.html").read)
      assert_equal [ "Back to the front desk" ], page.css("a[href='/']").map { it.text.strip }, code
    end
  end

  # Rechecked on a live install: the 404 read "isn't" with a straight apostrophe. Web pages use curly ones.
  test "the error pages' words use curly apostrophes, never straight ones" do
    PAGES.each do |code|
      page = Nokogiri::HTML(Rails.public_path.join("#{code}.html").read)
      words = page.at_css("body").text

      assert_no_match(/'/, words, code)
    end
    assert_includes Nokogiri::HTML(Rails.public_path.join("404.html").read).at_css("h1").text, "This page isn’t on file."
  end

  # The 404's sticky note fell back to a system face: the drawing is an <img>, which loads no font from outside
  # itself. Its words are set in Nanum Pen Script, the home page's hand, carried inside the drawing.
  test "the 404's sticky note is in the home page's handwriting" do
    drawing = Nokogiri::XML(Rails.public_path.join("brand/404.svg").read)
    style = drawing.at_css("style").text
    face = Rails.root.join("app/assets/fonts/nanum-pen-script.woff2").binread

    assert_includes style, %(@font-face { font-family: "Nanum Pen Script"; src: url("data:font/woff2;base64,#{Base64.strict_encode64(face)}"))
    assert_match(/\.hand \{ font-family: "Nanum Pen Script"/, style)
    assert_equal [ "Back in 5.", "(I'm not.", "Wrong page.)" ], drawing.css("text").map { it.text }
    drawing.css("text").each { assert_equal "hand", it["class"] }
  end

  test "the faces are served as plain files, the same as the app's own" do
    FONTS.each do |font|
      get "/fonts/#{font}.woff2"
      assert_response :success
      assert_equal Rails.root.join("app/assets/fonts/#{font}.woff2").binread, response.body.b, "public/fonts/#{font}.woff2 is a copy of the app's"
    end
  end

  test "Bricolage and Inter are gone from the public files" do
    %w[ bricolage-latin.woff2 bricolage-OFL.txt inter-latin.woff2 inter-OFL.txt ].each { assert_not Rails.public_path.join("fonts", it).exist?, it }
  end
end
