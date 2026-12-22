module InvocationsHelper
  # The names a call gives its own records (an event's id, a list, a note_id).
  RECORD_ID = /\A(?:id|list)\z|_ids?\z/

  # A card's fields as a self-serve owner reads them: no record ids, a time in
  # words in her assistant's time zone, as her reminder card says one
  # (Routine.in_words, PhoneNumberOrder::Place.zone_words), and a number as her
  # screens write one (Workspace::Contact.label). Anyone else sees them as given.
  # Only a whole value is rewritten: words she approves are shown as they go.
  def card_fields(invocation, values)
    return values unless invocation.agent.workspace.self_serve?

    zone = ActiveSupport::TimeZone[invocation.agent.time_zone] || ActiveSupport::TimeZone["UTC"]
    values.to_h.reject { |key, _| key.to_s.match?(RECORD_ID) }.transform_values { readable_field(it, zone) }
  end

  private
    def readable_field(value, zone)
      return value.map { readable_field(it, zone) } if value.is_a?(Array)
      time_in_words(value, zone) || number_in_words(value) || value
    end

    def number_in_words(value)
      return unless value.is_a?(String) && value.match?(/\A\+?\d{10,11}\z/)
      Workspace::Contact.normalize(value)&.then { Workspace::Contact.label(it) }
    end

    def time_in_words(value, zone)
      return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T/)
      "#{Routine.in_words(zone.iso8601(value), twelve_hour: true)} #{PhoneNumberOrder::Place.zone_words(zone.tzinfo.name)}"
    rescue ArgumentError
      nil
    end
end
