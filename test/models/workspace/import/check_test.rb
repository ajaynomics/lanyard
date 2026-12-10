require "test_helper"
require "pg"

class Workspace::Import::CheckTest < ActiveSupport::TestCase
  test "SQLite timestamp text matches the pinned PostgreSQL decoder without losing precision" do
    decoder = PG::TextDecoder::TimestampUtc.new
    readback = decoder.decode("2026-11-10 09:30:15.123")
    assert_equal checksum("2026-11-10 09:30:15.123000", :datetime), checksum(readback, :datetime)
    assert_not_equal checksum("2026-11-10 09:30:15.123001", :datetime), checksum(readback, :datetime)
    assert_not_equal checksum("2026-11-10 09:30:15.1230001", :datetime), checksum(readback, :datetime)
    assert_not_equal checksum(nil, :datetime), checksum(readback, :datetime)
    assert_equal checksum(nil, :datetime), checksum(nil, :text)
  end

  test "timestamps and dates do not coerce malformed text" do
    timestamp = PG::TextDecoder::TimestampUtc.new.decode("2026-03-01 00:00:00")
    assert_not_equal checksum("2026-02-29 00:00:00", :datetime), checksum(timestamp, :datetime)
    assert_not_equal checksum("2026-02-28 24:00:00", :datetime), checksum(timestamp, :datetime)

    date = PG::TextDecoder::Date.new.decode("2026-03-01")
    assert_equal checksum("2026-03-01", :date), checksum(date, :date)
    assert_not_equal checksum("2026-02-29", :date), checksum(date, :date)
  end

  test "timestamp-like text and binary still compare as stored" do
    text = "2026-11-10 09:30:15.123000"
    assert_not_equal checksum(text, :text), checksum("2026-11-10 09:30:15.123", :text)
    assert_not_equal checksum(text.b, :binary), checksum("2026-11-10 09:30:15.123".b, :binary)
    assert_not_equal checksum(text.b, :datetime), checksum(text, :datetime)
  end

  private
    def checksum(value, type)
      Workspace::Import::Check.new(nil).send(:checksum, [ [ 1, value ] ], [ nil, type ])
    end
end
