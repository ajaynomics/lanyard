require "rack"

# A stand-in for the part of Google Drive's and Docs' REST APIs the connector
# uses (McpServer::Google), as one Rack app that tests reach through WebMock
# (`stub_request(:any, FakeGoogleDrive::HOSTS).to_rack(drive)`).
#
# It keeps the person's files, each a Doc with its text, and which of them
# the app made or was given. It answers as Google does: about, files.list by
# a search (trashed, name =, name contains, fullText contains, joined by
# and), files.get, permissions.list and .create, documents.create and
# documents.batchUpdate (insertText at an index or the end, replaceAllText).
# A token granted all of Drive reaches every file; one granted drive.file
# only those the app made or was given: any other is missing from a search,
# 404 to Drive and 403 to Docs, as Google does. A call its token's scope
# doesn't allow at all is 403 ACCESS_TOKEN_SCOPE_INSUFFICIENT. Every change
# is kept in `changes`, so a test sees exactly what was asked of it.
class FakeGoogleDrive
  DRIVE = "https://www.googleapis.com/drive/v3".freeze
  DOCS = "https://docs.googleapis.com/v1".freeze
  HOSTS = %r{\A(#{Regexp.escape(DRIVE)}|#{Regexp.escape(DOCS)})/}
  AUTH = "https://www.googleapis.com/auth/".freeze
  DOC = "application/vnd.google-apps.document".freeze
  EVERY_FILE = %w[ drive drive.readonly ].freeze
  # Each kind of call's scopes, any one of which allows it.
  READS = %w[ drive drive.readonly drive.file ].freeze
  WRITES = %w[ drive drive.file ].freeze
  EDITS = %w[ drive drive.file documents ].freeze

  attr_reader :files, :changes

  # owner: the account's address. scopes: each access token and the scope it was granted.
  def initialize(owner:, scopes:)
    @owner, @scopes, @files, @changes = owner, scopes, {}, []
  end

  # A Doc the person can edit: theirs, or `owner`'s shared with them; `app` when the app made it or was given it.
  def add(id, name:, text:, app: false, owner: @owner)
    permissions = [ { "id" => "owner", "type" => "user", "role" => "owner", "emailAddress" => owner } ]
    permissions << { "id" => "p1", "type" => "user", "role" => "writer", "emailAddress" => @owner } unless owner == @owner
    @files[id] = { "id" => id, "name" => name, "mimeType" => DOC, "text" => text, "app" => app, "owner" => owner, "permissions" => permissions }
  end

  def text_of(id) = @files.fetch(id)["text"]

  def call(env)
    request = Rack::Request.new(env)
    url = request.url.split("?").first
    case [ request.request_method, url ]
    in [ "GET", "#{DRIVE}/about" ] then allowed(request, READS) { json(user: { emailAddress: @owner }) }
    in [ "GET", "#{DRIVE}/files" ] then allowed(request, READS) { |every| json(files: search(request.GET["q"].to_s, every).map { metadata(it) }) }
    in [ "GET", %r{\A#{DRIVE}/files/([\w-]+)\z} ] then allowed(request, READS) { |every| reached($1, every, 404) { json(metadata(@files[$1])) } }
    in [ "GET", %r{\A#{DRIVE}/files/([\w-]+)/permissions\z} ] then allowed(request, READS) { |every| reached($1, every, 404) { json(permissions: @files[$1]["permissions"]) } }
    in [ "POST", %r{\A#{DRIVE}/files/([\w-]+)/permissions\z} ] then allowed(request, WRITES) { |every| reached($1, every, 404) { json(share($1, JSON.parse(request.body.read), request.GET)) } }
    in [ "POST", "#{DOCS}/documents" ] then allowed(request, EDITS) { json(create(JSON.parse(request.body.read))) }
    in [ "POST", %r{\A#{DOCS}/documents/([\w-]+):batchUpdate\z} ] then allowed(request, EDITS) { |every| reached($1, every, 403) { json(edit($1, JSON.parse(request.body.read))) } }
    else error(404, "Not Found")
    end
  end

  private
    def metadata(file) = file.slice("id", "name", "mimeType").merge("owners" => [ { "emailAddress" => file["owner"] } ])

    def search(query, every)
      terms = query.split(/\s+and\s+/i).map { it.delete_prefix("(").delete_suffix(")").strip }
      @files.values.select { |file| (every || file["app"]) && terms.all? { matches?(file, it) } }
    end

    def matches?(file, term)
      case term
      when "trashed = false" then true
      when /\Aname = '(.*)'\z/ then file["name"] == $1
      when /\Aname contains '(.*)'\z/ then file["name"].downcase.include?($1.downcase)
      when /\AfullText contains '(.*)'\z/ then "#{file['name']} #{file['text']}".downcase.include?($1.downcase)
      else raise ArgumentError, "FakeGoogleDrive doesn't search by #{term}"
      end
    end

    def create(body)
      id = "doc-#{@files.size + 1}"
      @changes << { create: id }
      add(id, name: body.fetch("title"), text: "\n", app: true)
      { documentId: id, title: body["title"] }
    end

    def edit(id, body)
      requests = body.fetch("requests")
      @changes << { edit: id, requests: requests.map { it.keys.sole } }
      requests.each { |request| @files[id]["text"] = edited(@files[id]["text"], request) }
      { documentId: id, replies: requests.map { {} } }
    end

    # Docs' own edits, as far as the tests need: any other fails the test that sent it.
    def edited(text, request)
      insert, replace = request["insertText"], request["replaceAllText"]
      if insert&.key?("endOfSegmentLocation") then text.chomp + insert.fetch("text") + "\n"
      elsif insert then text.dup.insert(insert.dig("location", "index") - 1, insert.fetch("text"))
      elsif replace then text.gsub(replace.dig("containsText", "text"), replace.fetch("replaceText"))
      else raise ArgumentError, "FakeGoogleDrive doesn't make #{request.keys.sole}"
      end
    end

    def share(id, body, query)
      @changes << { share: id, with: body["emailAddress"] || body["domain"] || body["type"], notify: query["sendNotificationEmail"] }
      permission = { "id" => "p#{@files[id]['permissions'].size}", "type" => body["type"], "role" => body["role"],
        "emailAddress" => body["emailAddress"], "domain" => body["domain"] }.compact
      @files[id]["permissions"] << permission
      permission
    end

    def reached(id, every, refusal)
      return yield if @files.key?(id) && (every || @files[id]["app"])
      refusal == 404 ? error(404, "File not found: #{id}.") : error(403, "The caller does not have permission")
    end

    # Yields whether the token reaches every file, or only the app's.
    def allowed(request, scopes)
      token = request.get_header("HTTP_AUTHORIZATION").to_s.delete_prefix("Bearer ")
      granted = @scopes.fetch(token, "").split.map { it.delete_prefix(AUTH) }
      return yield(EVERY_FILE.intersect?(granted)) if scopes.intersect?(granted)
      [ 403, { "Content-Type" => "application/json" }, [ { error: { code: 403, message: "Request had insufficient authentication scopes.",
        details: [ { "@type" => "type.googleapis.com/google.rpc.ErrorInfo", reason: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", domain: "googleapis.com" } ] } }.to_json ] ]
    end

    def error(code, message) = [ code, { "Content-Type" => "application/json" }, [ { error: { code: code, message: message } }.to_json ] ]
    def json(body) = [ 200, { "Content-Type" => "application/json" }, [ body.to_json ] ]
end
