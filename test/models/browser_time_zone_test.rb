require "test_helper"

class BrowserTimeZoneTest < ActiveSupport::TestCase
  test "a place the zones name is that name" do
    assert_equal "Pacific Time (US & Canada)", BrowserTimeZone.rails_name("America/Los_Angeles")
    assert_equal "London", BrowserTimeZone.rails_name("Europe/London")
    assert_equal "Kolkata", BrowserTimeZone.rails_name(" Asia/Kolkata ")
    assert_equal "UTC", BrowserTimeZone.rails_name("UTC")
  end

  test "a place they don't name takes a zone whose clocks match it, winter and summer" do
    assert_equal "Eastern Time (US & Canada)", BrowserTimeZone.rails_name("America/Toronto")
  end

  test "no zone, or a name that is none, is nil" do
    assert_nil BrowserTimeZone.rails_name(nil)
    assert_nil BrowserTimeZone.rails_name("")
    assert_nil BrowserTimeZone.rails_name("Mars/Olympus")
  end
end
