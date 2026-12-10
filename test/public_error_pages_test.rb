require "test_helper"

# The static pages a person sees when something goes wrong: in the office's own
# words, never the stock Rails ones.
class PublicErrorPagesTest < ActiveSupport::TestCase
  HEADINGS = {
    "404" => "This page isn’t on file.",
    "500" => "Something broke on our end.",
    "422" => "That form didn’t go through."
  }

  HEADINGS.each do |status, heading|
    test "#{status} says what happened, in the office's words" do
      page = Rails.root.join("public/#{status}.html").read

      assert_includes page, "<h1>#{heading}</h1>"
      assert_no_match(/agent/i, page)
      assert_no_match(/\bAI\b/, page)
      assert_not_includes page, "\u2014"
    end
  end

  test "the fonts the pages ask for are here, not on a CDN" do
    HEADINGS.each_key do |status|
      page = Rails.root.join("public/#{status}.html").read

      page.scan(/url\("([^"]+)"\)/).flatten.each { |font| assert Rails.root.join("public#{font}").exist?, font }
      assert_no_match %r{https?://}, page.gsub(%r{mailto:\S+}, "")
    end
  end
end
