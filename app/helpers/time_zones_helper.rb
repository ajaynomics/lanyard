# An agent's time zone choices: Canada's zones in words first, west to east, then every other under
# Other time zones. Her time zone keeps the Rails zone names Agent validates; the sending zone, the
# identifiers a browser names ("America/Toronto"), as sign-up keeps it (User#take_time_zone).
module TimeZonesHelper
  CANADA_ZONES = { "Pacific Time (Canada)" => "America/Vancouver", "Alberta" => "America/Edmonton", "Saskatchewan" => "America/Regina",
    "Manitoba" => "America/Winnipeg", "Eastern Time (US & Canada)" => "America/Toronto", "Atlantic Time (Canada)" => "America/Halifax",
    "Newfoundland" => "America/St_Johns" }.freeze

  def time_zone_choices(selected, identifiers: false)
    value = identifiers ? ->(zone) { CANADA_ZONES.fetch(zone.name, zone.tzinfo.name) } : :name.to_proc
    canada, others = ActiveSupport::TimeZone.all.partition { CANADA_ZONES.key?(it.name) }
    canada = canada.sort_by { CANADA_ZONES.keys.index(it.name) }.map { [ time_zone_in_words(it), value.(it) ] }
    # Names sharing an identifier (Edinburgh, London) as one choice, the place's own name where one is.
    others = others.group_by(&value).map { |id, zones| zones.min_by { it.name == id.split("/").last.tr("_", " ") ? 0 : 1 } } if identifiers
    others = others.map { [ it.to_s, value.(it) ] }
    choices = canada + others
    kept = selected_zone(selected, value, choices)
    # A saved zone no choice names keeps its own, by its name, so a save never changes it.
    own = selected.present? && kept.nil? ? options_for_select([ [ selected.to_s, selected.to_s ] ], selected) : "".html_safe
    selected = kept || selected
    own + options_for_select(canada, selected) + grouped_options_for_select({ "Other time zones…" => others }, selected)
  end

  private
    # The choice that is this very zone, kept in the other form ("London" for Europe/London); nil for one no
    # choice names ("America/Swift_Current"), never a different zone with the same clocks.
    def selected_zone(selected, value, choices)
      return selected if choices.any? { it.last == selected }
      zone = ActiveSupport::TimeZone[selected.to_s]
      same = zone && value.(zone)
      same if choices.any? { it.last == same }
    end
end
