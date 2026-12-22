require "rack"

# A stand-in for the part of Gmail's REST API the connector uses to find and
# change threads (McpServer::Google), as one Rack app that tests reach through
# WebMock (`stub_request(:any, %r{\A#{FakeGmail::BASE}}).to_rack(gmail)`).
#
# It keeps a mailbox of threads, each message with its headers and labels, and
# answers as Gmail does: threads.list by a search (from:, subject:, label:,
# in:, is:unread and plain words, all of which must match), threads.get with
# metadata, threads.modify adding and removing labels on every message,
# threads.trash, labels.list, 404 for a thread it doesn't have, and 403
# ACCESS_TOKEN_SCOPE_INSUFFICIENT for a change made with a token whose scope
# can't change mail. Every change is kept in `changes`, so a test sees exactly
# what was asked of it.
class FakeGmail
  BASE = "https://gmail.googleapis.com/gmail/v1/users/me".freeze
  CHANGES_MAIL = %w[ https://www.googleapis.com/auth/gmail.modify https://mail.google.com/ ].freeze
  SYSTEM_LABELS = %w[ INBOX UNREAD STARRED IMPORTANT SENT DRAFT TRASH SPAM ].freeze

  Message = Struct.new(:id, :from, :subject, :snippet, :labels, keyword_init: true)

  attr_reader :threads, :changes, :labels

  # scopes: each access token and the scope it was granted.
  def initialize(scopes:)
    @scopes, @threads, @changes, @labels = scopes, {}, [], {}
  end

  # A thread of one message, in the inbox and unread unless `labels` says otherwise.
  def deliver(id, from:, subject:, snippet: "", labels: %w[ INBOX UNREAD ])
    @threads[id] = [ Message.new(id: "#{id}-m1", from: from, subject: subject, snippet: snippet, labels: labels.dup) ]
  end

  def add_label(id, name) = @labels[id] = name

  def labels_of(thread_id) = @threads.fetch(thread_id).flat_map(&:labels).uniq

  def call(env)
    request = Rack::Request.new(env)
    path = request.path.delete_prefix(URI(BASE).path)
    case [ request.request_method, path ]
    in [ "GET", "/threads" ] then json(list(request.GET["q"].to_s, request.GET["maxResults"].to_i))
    in [ "GET", %r{\A/threads/([\w-]+)\z} ] then found($1) { json(thread($1)) }
    in [ "POST", %r{\A/threads/([\w-]+)/modify\z} ] then changing(request) { found($1) { json(modify($1, JSON.parse(request.body.read))) } }
    in [ "POST", %r{\A/threads/([\w-]+)/trash\z} ] then changing(request) { found($1) { json(trash($1)) } }
    in [ "GET", "/labels" ] then json(labels: label_list)
    else [ 404, { "Content-Type" => "application/json" }, [ { error: { code: 404, message: "Not Found" } }.to_json ] ]
    end
  end

  private
    def list(query, limit)
      terms = query.split
      ids = @threads.select { |_, messages| terms.all? { |term| messages.any? { matches?(it, term) } } }.keys
      ids = ids.first(limit) if limit.positive?
      { threads: ids.map { { id: it } }, resultSizeEstimate: ids.size }
    end

    def matches?(message, term)
      field, value = term.include?(":") ? term.downcase.split(":", 2) : [ nil, term.downcase ]
      case field
      when "from" then message.from.downcase.include?(value)
      when "subject" then message.subject.downcase.include?(value)
      when "label", "in" then message.labels.map(&:downcase).include?(value)
      when "is" then value == "unread" ? message.labels.include?("UNREAD") : false
      else [ message.from, message.subject, message.snippet ].any? { it.downcase.include?(value) }
      end
    end

    def thread(id)
      { id: id, messages: @threads.fetch(id).map { |message|
        { id: message.id, threadId: id, labelIds: message.labels, snippet: message.snippet,
          payload: { headers: [ { name: "From", value: message.from }, { name: "Subject", value: message.subject } ] } } } }
    end

    def modify(id, body)
      add, remove = Array(body["addLabelIds"]), Array(body["removeLabelIds"])
      @changes << { thread: id, add: add, remove: remove }
      @threads.fetch(id).each { |message| message.labels = (message.labels - remove + add).uniq }
      thread(id)
    end

    def trash(id)
      @changes << { thread: id, trash: true }
      @threads.fetch(id).each { |message| message.labels = (message.labels - [ "INBOX" ] + [ "TRASH" ]).uniq }
      thread(id)
    end

    def label_list = (SYSTEM_LABELS.map { { id: it, name: it, type: "system" } } + @labels.map { |id, name| { id: id, name: name, type: "user" } })

    def found(id)
      return yield if @threads.key?(id)
      [ 404, { "Content-Type" => "application/json" }, [ { error: { code: 404, message: "Requested entity was not found." } }.to_json ] ]
    end

    def changing(request)
      token = request.get_header("HTTP_AUTHORIZATION").to_s.delete_prefix("Bearer ")
      return yield if CHANGES_MAIL.intersect?(@scopes.fetch(token, "").split)
      [ 403, { "Content-Type" => "application/json" }, [ { error: { code: 403, message: "Request had insufficient authentication scopes.",
        details: [ { "@type" => "type.googleapis.com/google.rpc.ErrorInfo", reason: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", domain: "googleapis.com" } ] } }.to_json ] ]
    end

    def json(body) = [ 200, { "Content-Type" => "application/json" }, [ body.to_json ] ]
end
