# Shared preview concern for delete tools that ask: fetches human details in
# InvocationPreviewJob without blocking Allow once when a lookup fails.
module Tool::DeletePreview
  extend ActiveSupport::Concern

  DAYS = { "SU" => "Sunday", "MO" => "Monday", "TU" => "Tuesday", "WE" => "Wednesday",
           "TH" => "Thursday", "FR" => "Friday", "SA" => "Saturday" }.freeze
  ORDINALS = { 1 => "1st", 2 => "2nd", 3 => "3rd", 4 => "4th", 5 => "5th", -1 => "last" }.freeze
  UNITS = { "DAILY" => "day", "WEEKLY" => "week", "MONTHLY" => "month", "YEARLY" => "year" }.freeze

  def previews? = true
  def preview_required? = false
  def details(_arguments) = invocation.preview&.dig("fields") || {}

  def self.found(title:, fields:, **extra)
    clean = fields.each_with_object({}) do |(key, value), out|
      text = value.to_s.strip
      out[key.to_s] = text if text.present?
    end
    { "title" => title, "fields" => clean, **extra.stringify_keys }.compact
  end

  def self.unavailable(title:, message:)
    { "title" => title, "unavailable" => message }.compact
  end

  def self.quoted(prefix, value, fallback:, suffix: "?")
    clean = value.to_s.squish.presence
    clean ? "#{prefix} “#{clean}”#{suffix}" : "#{fallback}#{suffix}"
  end

  def self.first_line(text) = text.to_s.lines.map(&:squish).find(&:present?)

  def self.format_due(value, zone)
    at = parse_moment(value, zone) or return
    at.is_a?(Date) ? "#{at.strftime("%a %-d %b %Y")}, all day" : "#{at.strftime("%a %-d %b %Y")} at #{clock(at)}"
  end

  def self.format_when(start_value, end_value, zone, exclusive_all_day_end: true)
    start_at = parse_moment(start_value, zone) or return
    end_at = parse_moment(end_value, zone)
    if start_at.is_a?(Date)
      finish = end_at.is_a?(Date) ? (exclusive_all_day_end ? end_at - 1 : end_at) : end_at&.to_date
      finish && finish > start_at ? "#{start_at.strftime("%a %-d %b %Y")} to #{finish.strftime("%a %-d %b %Y")}, all day" : "#{start_at.strftime("%a %-d %b %Y")}, all day"
    elsif end_at.nil? || end_at == start_at
      "#{start_at.strftime("%a %-d %b %Y")}, #{clock(start_at)}"
    elsif end_at.to_date == start_at.to_date
      "#{start_at.strftime("%a %-d %b %Y")}, #{clock(start_at)} to #{clock(end_at)}"
    else
      "#{start_at.strftime("%a %-d %b %Y")}, #{clock(start_at)} to #{end_at.strftime("%a %-d %b %Y")}, #{clock(end_at)}"
    end
  end

  def self.repeat_in_words(rule)
    raw = rule.respond_to?(:value_ical) ? rule.value_ical : rule.to_s
    clean = raw.strip.sub(/\ARRULE:/i, "")
    return if clean.blank?

    parts = clean.split(";").each_with_object({}) do |pair, map|
      key, value = pair.split("=", 2)
      map[key.upcase] = value if key.present? && value.present?
    end
    unit = UNITS[parts["FREQ"]&.upcase] or return clean

    interval = parts["INTERVAL"].to_i
    phrase = interval > 1 ? "Every #{interval} #{unit.pluralize}" : "Every #{unit}"
    phrase += " on #{format_days(parts["BYDAY"])}" if parts["BYDAY"].present?
    if parts["BYMONTHDAY"].present?
      days = parts["BYMONTHDAY"].split(",").map(&:strip).compact_blank
      phrase += " on day #{days.to_sentence}" if days.any?
    end
    if (count = parts["COUNT"].to_i).positive?
      phrase += " (#{count} #{"time".pluralize(count)})"
    elsif parts["UNTIL"].present? && (until_date = parse_rrule_until(parts["UNTIL"]))
      phrase += " until #{until_date.strftime("%-d %b %Y")}"
    end
    phrase
  end

  private_class_method def self.parse_moment(value, zone)
    return if value.blank?

    unwrapped = value.respond_to?(:value) ? value.value : value
    case unwrapped
    when DateTime, Time then unwrapped.in_time_zone(zone)
    when Date then unwrapped
    when String then unwrapped.strip.then { it.match?(/\A\d{4}-\d{2}-\d{2}\z/) ? Date.iso8601(it) : zone.iso8601(it) }
    end
  rescue ArgumentError
    nil
  end

  private_class_method def self.clock(time) = time.strftime("%-l:%M %p").strip

  private_class_method def self.format_days(spec)
    spec.split(",").filter_map do |token|
      match = token.strip.match(/\A([+-]?\d+)?([A-Z]{2})\z/i) or next
      day = DAYS[match[2].upcase] or next
      match[1].present? ? "the #{ORDINALS[match[1].to_i] || match[1]} #{day}" : day
    end.to_sentence
  end

  private_class_method def self.parse_rrule_until(value)
    digits = value.to_s[/\A\d{8}/] or return
    Date.strptime(digits, "%Y%m%d")
  rescue ArgumentError
    nil
  end
end
