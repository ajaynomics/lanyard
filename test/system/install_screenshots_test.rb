require "test_helper"

# The pictures a browser's install sheet shows (pwa/manifest.json.erb), taken
# by `RAILS_ENV=test bin/rails screenshots` from made-up agents so they show the app as it is.
# Every run checks the committed pictures exist at their expected sizes.
class InstallScreenshotsTest < ActiveSupport::TestCase
  SHOTS = { "wide" => [ 1280, 800 ], "narrow" => [ 390, 844 ] }.freeze

  test "the install sheet's pictures are the app at its sizes" do
    SHOTS.each do |form_factor, (width, height)|
      path = Rails.public_path.join("screenshots/#{form_factor}.png")
      assert path.file?, "#{path} is missing; run RAILS_ENV=test bin/rails screenshots"
      assert_equal [ width, height ], path.binread.byteslice(16, 8).unpack("N2"),
        "#{path} is not #{width}x#{height}; run RAILS_ENV=test bin/rails screenshots"
    end
  end
end
