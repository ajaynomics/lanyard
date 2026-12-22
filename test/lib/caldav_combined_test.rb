require "test_helper"

class CaldavCombinedTest < ActiveSupport::TestCase
  test "partial calendar source error is reported via Rails.error while keeping other lists and unreachable reasons" do
    own = Object.new
    own.define_singleton_method(:lists) do
      [ { list: "work", name: "Work", kinds: %w[ events ], own: true } ]
    end

    broken = Object.new
    broken.define_singleton_method(:list) { "family" }
    broken.define_singleton_method(:lists) do
      raise DurableAssistants::Caldav::Error.new("The calendar server couldn't list the calendars (HTTP 503).", status: 503)
    end

    combined = DurableAssistants::Caldav::Combined.new(own, [ broken ])
    lists = nil
    report = assert_error_reported(DurableAssistants::Caldav::Error) do
      lists = combined.lists
    end

    assert report.handled
    assert_equal "The calendar server couldn't list the calendars (HTTP 503).", report.error.message
    assert_equal [ "work" ], lists.pluck(:list)
    assert_equal [ "The calendar server couldn't list the calendars (HTTP 503)." ], combined.unreachable
  end

  # Tool::CalendarDelete: only a list the agent's own account owns, and that its own account is the one asked, is its own.
  test "own_list? is true only for a list its own account owns, the client a call would go to" do
    own = Object.new
    own.define_singleton_method(:lists) do
      [ { list: "work", name: "Work", kinds: %w[ events ], own: true }, { list: "robin", name: "Robin", kinds: %w[ tasks ], own: false },
        { list: "family", name: "Family", kinds: %w[ events ], own: true }, { list: "home", name: "Home", kinds: %w[ events ], own: true } ]
    end
    linked = Object.new
    linked.define_singleton_method(:list) { "family" }
    read_only = Object.new
    read_only.define_singleton_method(:list?) { it == "home" }

    combined = DurableAssistants::Caldav::Combined.new(own, [ linked ], [ read_only ])

    assert combined.own_list?("work")
    assert_not combined.own_list?("robin"), "shared into its home"
    assert_not combined.own_list?("family"), "a linked calendar's name wins"
    assert_not combined.own_list?("home"), "a read-only server's name wins"
    assert_not combined.own_list?("elsewhere"), "not among its lists"
    assert_not DurableAssistants::Caldav::Combined.new(nil, [ linked ]).own_list?("family"), "no account of its own"
  end

  test "own_list? is false, and says so to Rails.error, when its own account can't list its lists" do
    own = Object.new
    own.define_singleton_method(:lists) { raise DurableAssistants::Caldav::Error.new("The calendar server couldn't list the calendars (HTTP 503).", status: 503) }

    report = assert_error_reported(DurableAssistants::Caldav::Error) { assert_not DurableAssistants::Caldav::Combined.new(own, []).own_list?("work") }
    assert report.handled
  end
end
