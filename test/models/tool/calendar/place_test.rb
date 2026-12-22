require "test_helper"

class Tool::Calendar::PlaceTest < ActiveSupport::TestCase
  test "alarm? distinguishes location alarms from timed alarms and alarm! replaces only the location alarm" do
    todo = Icalendar::Todo.new
    todo.summary = "Pick up keys"
    todo.alarm do |timed|
      timed.action = "DISPLAY"
      timed.description = "Timed"
      timed.trigger = "-PT15M"
    end
    todo.alarm do |old_place|
      old_place.action = "DISPLAY"
      old_place.description = "Reminder"
      old_place.append_custom_property("x_apple_proximity", "ARRIVE")
      old_place.append_custom_property("x_apple_structured_location",
        Icalendar::Values::Uri.new("geo:43.65,-79.38", "value" => "URI", "x-title" => "Office"))
    end

    timed_alarm, location_alarm = todo.alarms
    assert_not Tool::Calendar::Place.alarm?(timed_alarm)
    assert Tool::Calendar::Place.alarm?(location_alarm)

    place, proximity = Tool::Calendar::Place.of(todo)
    assert_equal "Office", place.title
    assert_equal "arrive", proximity

    place.alarm!(todo, "leave")
    assert_equal 2, todo.alarms.size, "preserves the timed alarm and replaces only the location alarm"
    assert_not Tool::Calendar::Place.alarm?(todo.alarms.first)

    updated_place, updated_proximity = Tool::Calendar::Place.of(todo)
    assert_equal "Office", updated_place.title
    assert_equal "leave", updated_proximity
    written = todo.alarms.last
    assert_equal "DEPART", written.custom_property("x_apple_proximity").first.to_s
    alarm_uid = written.custom_property("x_wr_alarmuid").first.to_s
    assert_predicate alarm_uid, :present?
    assert_includes written.to_ical, "UID:#{alarm_uid}"

    assert_raises(KeyError) { place.alarm!(todo, "nearby") }
  end

  test "on returns nil when geo URI or x-title is missing" do
    alarm = Icalendar::Alarm.new
    alarm.append_custom_property("x_apple_proximity", "ARRIVE")
    alarm.append_custom_property("x_apple_structured_location",
      Icalendar::Values::Uri.new("https://example.test/place", "value" => "URI", "x-title" => "Office"))
    assert_nil Tool::Calendar::Place.on(alarm)

    no_title = Icalendar::Alarm.new
    no_title.append_custom_property("x_apple_proximity", "ARRIVE")
    no_title.append_custom_property("x_apple_structured_location",
      Icalendar::Values::Uri.new("geo:43.65,-79.38", "value" => "URI"))
    assert_nil Tool::Calendar::Place.on(no_title)
  end
end
