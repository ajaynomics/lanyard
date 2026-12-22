require "rack"

# A stand-in for the part of Google Calendar's REST API the connector uses
# (McpServer::Google), as one Rack app that tests reach through WebMock
# (`stub_request(:any, %r{\A#{FakeGoogleCalendar::BASE}}).to_rack(calendar)`).
#
# It keeps one primary calendar of events and answers as Calendar does:
# calendarList, events.list between two times or matching words (single
# events, in start order), events.get, events.insert, events.patch (only the
# fields sent change) and events.delete, 404 for an event it doesn't have,
# and 403 ACCESS_TOKEN_SCOPE_INSUFFICIENT for a call its token's scope
# doesn't allow, by Google's own table for each method. Every change is kept
# in `changes`, with the sendUpdates it was made with, so a test sees exactly
# what was asked of it and whether guests were told.
class FakeGoogleCalendar
  BASE = "https://www.googleapis.com/calendar/v3".freeze
  AUTH = "https://www.googleapis.com/auth/".freeze
  # Each method's scopes, any one of which allows it.
  LISTS = %w[ calendar calendar.readonly calendar.calendarlist calendar.calendarlist.readonly ].freeze
  READS = %w[ calendar calendar.readonly calendar.events calendar.events.readonly ].freeze
  WRITES = %w[ calendar calendar.events ].freeze

  attr_reader :events, :changes

  # owner: the primary calendar's id, its account's address. scopes: each access token and the scope it was granted.
  def initialize(owner:, scopes:)
    @owner, @scopes, @events, @changes = owner, scopes, {}, []
  end

  # An event on the primary calendar; `attendees` are guests' addresses.
  def add(id, summary:, start:, finish:, attendees: [])
    @events[id] = { "id" => id, "summary" => summary, "status" => "confirmed", "organizer" => { "email" => @owner },
      "start" => { "dateTime" => start }, "end" => { "dateTime" => finish },
      "attendees" => attendees.map { { "email" => it, "responseStatus" => "needsAction" } }.presence }.compact
  end

  def call(env)
    request = Rack::Request.new(env)
    path = request.path.delete_prefix(URI(BASE).path)
    case [ request.request_method, path ]
    in [ "GET", "/users/me/calendarList" ] then allowed(request, LISTS) { json(items: [ primary ]) }
    in [ "GET", "/users/me/calendarList/primary" ] then allowed(request, LISTS) { json(primary) }
    in [ "GET", %r{\A/calendars/primary/events\z} ] then allowed(request, READS) { json(list(request.GET)) }
    in [ "GET", %r{\A/calendars/primary/events/([\w-]+)\z} ] then allowed(request, READS) { found($1) { json(@events[$1]) } }
    in [ "POST", %r{\A/calendars/primary/events\z} ] then allowed(request, WRITES) { json(insert(JSON.parse(request.body.read), request.GET)) }
    in [ "PATCH", %r{\A/calendars/primary/events/([\w-]+)\z} ] then allowed(request, WRITES) { found($1) { json(patch($1, JSON.parse(request.body.read), request.GET)) } }
    in [ "DELETE", %r{\A/calendars/primary/events/([\w-]+)\z} ] then allowed(request, WRITES) { found($1) { delete($1, request.GET) } }
    else error(404, "Not Found")
    end
  end

  private
    def primary = { id: @owner, summary: @owner, primary: true, accessRole: "owner", timeZone: "America/Vancouver" }

    def list(query)
      from, to, words = query["timeMin"]&.then { Time.iso8601(it) }, query["timeMax"]&.then { Time.iso8601(it) }, query["q"].to_s.downcase
      items = @events.values.select do |event|
        starts, ends = Time.iso8601(event.dig("start", "dateTime")), Time.iso8601(event.dig("end", "dateTime"))
        (from.nil? || ends > from) && (to.nil? || starts < to) && (words.empty? || event["summary"].downcase.include?(words))
      end
      { items: items.sort_by { it.dig("start", "dateTime") }, timeZone: "America/Vancouver" }
    end

    def insert(body, query)
      id = "e#{@events.size + 1}"
      @changes << { insert: id, send_updates: query["sendUpdates"] }
      @events[id] = body.merge("id" => id, "status" => "confirmed", "organizer" => { "email" => @owner })
    end

    def patch(id, body, query)
      @changes << { patch: id, fields: body.keys.sort, send_updates: query["sendUpdates"] }
      @events[id] = @events[id].merge(body)
    end

    def delete(id, query)
      @changes << { delete: id, send_updates: query["sendUpdates"] }
      @events.delete(id)
      [ 204, {}, [] ]
    end

    def found(id)
      @events.key?(id) ? yield : error(404, "Not Found")
    end

    def allowed(request, scopes)
      token = request.get_header("HTTP_AUTHORIZATION").to_s.delete_prefix("Bearer ")
      granted = @scopes.fetch(token, "").split.map { it.delete_prefix(AUTH) }
      return yield if scopes.intersect?(granted)
      [ 403, { "Content-Type" => "application/json" }, [ { error: { code: 403, message: "Request had insufficient authentication scopes.",
        details: [ { "@type" => "type.googleapis.com/google.rpc.ErrorInfo", reason: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", domain: "googleapis.com" } ] } }.to_json ] ]
    end

    def error(code, message) = [ code, { "Content-Type" => "application/json" }, [ { error: { code: code, message: message } }.to_json ] ]
    def json(body) = [ 200, { "Content-Type" => "application/json" }, [ body.to_json ] ]
end
