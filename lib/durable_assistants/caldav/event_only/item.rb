module DurableAssistants
  class Caldav
    class EventOnly
      # Check the wire form as well as the parsed events: a parser can ignore a
      # component or property that the calendar server would act on.
      class Item
        CHILDREN = { "VCALENDAR" => %w[ VEVENT VTIMEZONE ], "VEVENT" => %w[ VALARM ],
          "VTIMEZONE" => %w[ STANDARD DAYLIGHT ] }.freeze
        ORDINARY = {
          "VCALENDAR" => %w[ VERSION PRODID CALSCALE ],
          "VEVENT" => %w[ UID DTSTAMP DTSTART DTEND DURATION SUMMARY DESCRIPTION LOCATION TRANSP STATUS CLASS
                         RRULE RDATE EXDATE RECURRENCE-ID CREATED LAST-MODIFIED SEQUENCE ],
          "VTIMEZONE" => %w[ TZID LAST-MODIFIED ],
          "STANDARD" => %w[ DTSTART TZOFFSETFROM TZOFFSETTO RRULE RDATE TZNAME ],
          "DAYLIGHT" => %w[ DTSTART TZOFFSETFROM TZOFFSETTO RRULE RDATE TZNAME ]
        }.freeze
        ORDINARY_PARAMS = /\A(?:;(?:VALUE|TZID|LANGUAGE|RANGE)=(?:"[^"]*"|[^;":]+))*:/i
        FULL_ACCESS = {
          "VEVENT" => (ORDINARY["VEVENT"] + %w[ ATTENDEE ORGANIZER REQUEST-STATUS ]).freeze,
          "VALARM" => %w[ ACTION TRIGGER DESCRIPTION SUMMARY DURATION REPEAT UID ACKNOWLEDGED PROXIMITY ATTENDEE ].freeze
        }.freeze
        FULL_ACCESS_PARAMS = /\A(?:;(?:VALUE|TZID|LANGUAGE|RANGE|CN|CUTYPE|ROLE|PARTSTAT|RSVP|DIR|SENT-BY|DELEGATED-FROM|DELEGATED-TO|MEMBER|RELATED|ALTREP|EMAIL|SCHEDULE-AGENT|SCHEDULE-STATUS|SCHEDULE-FORCE-SEND|X-[A-Za-z0-9-]+)=(?:"[^"]*"|[^;":,]+)(?:,(?:"[^"]*"|[^;":,]+))*)*:/i

        def initialize(body, full_access: false)
          @body = body.to_s.dup.force_encoding(Encoding::UTF_8)
          @full_access = full_access == true
          @ordinary = true
          @has_guests = false
          check_shape!
        end

        def writable!(list: nil)
          return if @ordinary
          raise Error.new(EventOnly.invite_refusal(list), status: 403) if list && @has_guests && !@full_access
          refuse
        end

        def calendar
          parsed = Icalendar::Calendar.parse(@body)
          refuse unless parsed.size == 1 && parsed.first.events.any?
          parsed.first.tap { |cal| cal.events.each { |event| event.alarms.clear } unless @full_access }
        rescue ArgumentError, TypeError
          refuse
        end

        private
          def check_shape!
            refuse unless @body.valid_encoding? && !@body.match?(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]|\r(?!\n)/)
            stack = []
            seen_root = false
            events = 0
            @body.gsub(/\r?\n[ \t]/, "").split(/\r?\n/).each do |line|
              name = line[/\A([A-Za-z0-9-]+)[;:]/, 1]&.upcase
              refuse unless name
              case name
              when "BEGIN"
                kind = line[/\ABEGIN:([A-Za-z]+)\z/i, 1]&.upcase
                if stack.empty?
                  refuse if seen_root || kind != "VCALENDAR"
                  seen_root = true
                else
                  refuse unless CHILDREN.fetch(stack.last, []).include?(kind)
                end
                events += 1 if kind == "VEVENT"
                @ordinary = false if kind == "VALARM" && !@full_access
                stack << kind
              when "END"
                kind = line[/\AEND:([A-Za-z]+)\z/i, 1]&.upcase
                refuse unless kind && stack.pop == kind
              else
                refuse if stack.empty? || name == "METHOD"
                @has_guests ||= stack.last == "VEVENT" && name == "ATTENDEE"
                # Servers add their own X- properties to stored events; those never invite, alert or schedule.
                allowed = (@full_access ? FULL_ACCESS[stack.last] : nil) || ORDINARY.fetch(stack.last, [])
                params = @full_access ? FULL_ACCESS_PARAMS : ORDINARY_PARAMS
                @ordinary &&= name.start_with?("X-") || allowed.include?(name) && line[name.length..].match?(params)
              end
            end
            refuse unless seen_root && stack.empty? && events.positive?
          end

          def refuse
            message = @full_access ? "This calendar allows only events, without methods, attachments or non-event items." : "This calendar allows only ordinary events without guests, alarms or scheduling to be changed."
            raise Error.new(message, status: 403)
          end
      end
    end
  end
end
