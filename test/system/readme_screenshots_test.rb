require "test_helper"

# The README's walkthrough (docs/images/walkthrough-*.png), taken by
# `RAILS_ENV=test bin/rails screenshots` from a made-up person and agents. Every run checks
# the committed pictures exist at their expected size.
class ReadmeScreenshotsTest < ActiveSupport::TestCase
  SIZE = [ 1280, 800 ].freeze
  FRAMES = 4

  test "the README's walkthrough is the app at 1280x800" do
    1.upto(FRAMES) do |frame|
      path = Rails.root.join("docs/images/walkthrough-#{frame}.png")
      assert path.file?, "#{path} is missing; run RAILS_ENV=test bin/rails screenshots"
      assert_equal SIZE, path.binread.byteslice(16, 8).unpack("N2"),
        "#{path} is not #{SIZE.join("x")}; run RAILS_ENV=test bin/rails screenshots"
    end
  end
end
