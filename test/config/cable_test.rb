require "minitest/autorun"
require "yaml"

class CableTest < Minitest::Test
  # solid_cable reads message_retention as "<amount>.<unit>" (SolidCable::Configuration#parse_duration).
  # A subscriber starts at the newest row, so a row older than a few seconds is never read again;
  # ten minutes keeps the table small without dropping anything a live listener still needs.
  def test_production_keeps_cable_messages_for_ten_minutes
    production = YAML.load_file(File.expand_path("../../config/cable.yml", __dir__)).fetch("production")

    assert_equal "solid_cable", production.fetch("adapter")
    assert_equal "10.minutes", production.fetch("message_retention")
  end
end
