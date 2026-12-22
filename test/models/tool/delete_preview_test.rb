require "test_helper"

class Tool::DeletePreviewTest < ActiveSupport::TestCase
  ZONE = ActiveSupport::TimeZone["UTC"]

  test "format_due formats all-day dates, timed moments in zone, and returns nil for blank or invalid input" do
    assert_equal "Mon 14 Dec 2026, all day", Tool::DeletePreview.format_due("2026-12-14", ZONE)
    assert_equal "Mon 14 Dec 2026, all day", Tool::DeletePreview.format_due(Date.new(2026, 12, 14), ZONE)
    assert_equal "Mon 14 Dec 2026 at 3:30 PM", Tool::DeletePreview.format_due(Time.utc(2026, 12, 14, 15, 30), ZONE)
    assert_equal "Mon 14 Dec 2026 at 10:30 AM", Tool::DeletePreview.format_due(Time.utc(2026, 12, 14, 15, 30), ActiveSupport::TimeZone["Eastern Time (US & Canada)"])
    assert_nil Tool::DeletePreview.format_due("", ZONE)
    assert_nil Tool::DeletePreview.format_due("not-a-date", ZONE)
  end

  test "format_when handles single and multi-day all-day events, exclusive end dates, and timed spans" do
    assert_equal "Mon 14 Dec 2026, all day", Tool::DeletePreview.format_when("2026-12-14", "2026-12-15", ZONE)
    assert_equal "Mon 14 Dec 2026 to Tue 15 Dec 2026, all day",
      Tool::DeletePreview.format_when("2026-12-14", "2026-12-15", ZONE, exclusive_all_day_end: false)
    assert_equal "Mon 14 Dec 2026 to Wed 16 Dec 2026, all day", Tool::DeletePreview.format_when("2026-12-14", "2026-12-17", ZONE)

    start_at = Time.utc(2026, 12, 14, 10, 0)
    assert_equal "Mon 14 Dec 2026, 10:00 AM", Tool::DeletePreview.format_when(start_at, nil, ZONE)
    assert_equal "Mon 14 Dec 2026, 10:00 AM", Tool::DeletePreview.format_when(start_at, start_at, ZONE)
    assert_equal "Mon 14 Dec 2026, 10:00 AM to 11:30 AM",
      Tool::DeletePreview.format_when(start_at, Time.utc(2026, 12, 14, 11, 30), ZONE)
    assert_equal "Mon 14 Dec 2026, 10:00 AM to Tue 15 Dec 2026, 2:00 PM",
      Tool::DeletePreview.format_when(start_at, Time.utc(2026, 12, 15, 14, 0), ZONE)
    assert_nil Tool::DeletePreview.format_when(nil, nil, ZONE)
  end

  test "repeat_in_words turns RRULEs into plain phrases and handles blank or unknown frequencies" do
    assert_nil Tool::DeletePreview.repeat_in_words("  ")
    assert_equal "FREQ=HOURLY", Tool::DeletePreview.repeat_in_words("RRULE:FREQ=HOURLY")
    assert_equal "Every 2 weeks on Monday and Friday (4 times)",
      Tool::DeletePreview.repeat_in_words("FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,FR;COUNT=4")
    assert_equal "Every day (1 time)", Tool::DeletePreview.repeat_in_words("FREQ=DAILY;COUNT=1")
    assert_equal "Every month on the last Friday until 31 Jan 2027",
      Tool::DeletePreview.repeat_in_words("RRULE:FREQ=MONTHLY;BYDAY=-1FR;UNTIL=20270131T000000Z")
    assert_equal "Every month on day 1 and 15", Tool::DeletePreview.repeat_in_words("FREQ=MONTHLY;BYMONTHDAY=1,15")
  end
end
