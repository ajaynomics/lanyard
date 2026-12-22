require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class DriveWritesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  DRIVE = "https://www.googleapis.com/drive/v3".freeze
  UPLOAD_URL = "https://www.googleapis.com/upload/drive/v3/files".freeze
  UPLOAD = "mcp__drive__upload_file".freeze
  NAME = "Vacation: plan.pdf".freeze
  PATH = "/home/agent/files/#{NAME}".freeze
  PDF = "%PDF-1.7\x00\xff\r\nSynthetic plan".b.freeze
  FOLDER = "application/vnd.google-apps.folder".freeze

  setup do
    install_sidecar_settings
    @person = create_user
    @agent = @person.agents.sole
    @server = connector("drive")
    @conversation = create_conversation(make_core(@agent, @server))
  end
  teardown { remove_sidecar_settings }

  test "rename escapes an exact name and changes only the matched file's name" do
    name = "Sam's \\ plan.pdf"
    listed = search("name = 'Sam\\'s \\\\ plan.pdf'", files: [ { id: "old", name: name } ])
    renamed = patch("old", "New plan.pdf").to_return(json(id: "old", name: "New plan.pdf"))

    assert_equal({ "file_id" => "old", "name" => "New plan.pdf" }, rename(name, "New plan.pdf")["structuredContent"])
    assert_requested listed, times: 1
    assert_requested renamed, times: 1
  end

  test "rename refuses a name that matches on more than one page and lists all matches" do
    first = match("one", "sam@example.com")
    second = match("two", "jordan@example.com")
    search("name = 'Plan'", files: [ first ], nextPageToken: "p2")
    search("name = 'Plan'", page_token: "p2", files: [], nextPageToken: "p3")
    search("name = 'Plan'", page_token: "p3", files: [ second ])

    result = rename("Plan", "New")
    assert_equal false, result.dig("structuredContent", "renamed")
    assert_match(/more than one/i, result.dig("structuredContent", "error"))
    assert_equal [ [ "one", [ "sam@example.com" ], first[:webViewLink] ], [ "two", [ "jordan@example.com" ], second[:webViewLink] ] ],
      result.dig("structuredContent", "matches").map { it.values_at("file_id", "owners", "link") }
    assert_not_requested :patch, %r{#{DRIVE}/files/}
  end

  # A page token Drive gives again would be followed forever. The second ask
  # for that page raises in the stub, so a loop fails here rather than hangs.
  test "rename refuses when Drive gives a page token it gave before, and renames nothing" do
    search("name = 'Plan'", files: [ match("one", "sam@example.com") ], nextPageToken: "p2")
    again = search("name = 'Plan'", page_token: "p2", files: [], nextPageToken: "p2").then.to_raise(RuntimeError.new("asked again for the same page"))

    assert_refusal rename("Plan", "New"), /repeated a page/i
    assert_requested again, times: 1
    assert_not_requested :patch, %r{#{DRIVE}/files/}
  end

  test "rename refuses when there is no exact match" do
    search("name = 'Missing'", files: [])

    assert_refusal rename("Missing", "New"), /no.*exact name/i
    assert_not_requested :patch, %r{#{DRIVE}/files/}
  end

  test "rename refuses when Google cannot confirm it searched all files" do
    search("name = 'Plan'", files: [ match("one", "sam@example.com") ], incompleteSearch: true)

    assert_refusal rename("Plan", "New"), /incomplete/i
    assert_not_requested :patch, %r{#{DRIVE}/files/}
  end

  test "rename refuses a 403 on a file outside the grant without retry or renewal" do
    listed = search("name = 'Plan'", files: [ match("one", "sam@example.com") ])
    denied = patch("one", "New").to_return(status: 403, body: { error: { message: "App is not authorized" } }.to_json)

    assert_refusal rename("Plan", "New"), /outside what this connector may change/i
    assert_requested listed, times: 1
    assert_requested denied, times: 1
    assert_not_requested :post, DurableAssistants::Google::TOKEN_URL
  end

  test "drive_full renames a file the app did not create or open, using its existing grant" do
    full = connector("drive_full", gallery: McpServer.gallery_attributes(:drive).merge(oauth_scope: "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/documents"))
    search("name = 'Plan'", token: "drive_full-token", files: [ match("one", "sam@example.com").merge(isAppAuthorized: false) ])
    renamed = patch("one", "New", token: "drive_full-token").to_return(json(id: "one", name: "New"))

    assert_not_includes full.oauth_scope.split, "https://www.googleapis.com/auth/drive.file"
    assert_equal({ "file_id" => "one", "name" => "New" }, rename("Plan", "New", server: full)["structuredContent"])
    assert_requested renamed, times: 1
  end

  test "Drive upload takes one attachment and creates a root file with its bytes and original name, with no card" do
    stub = stub_request(:post, UPLOAD_URL).with(query: hash_including(uploadType: "multipart"), headers: authorization("drive-token"))
      .to_return do |request|
        boundary = request.headers.fetch("Content-Type")[/\Amultipart\/related; boundary=([a-f0-9]+)\z/, 1]
        assert boundary
        start, metadata, media, finish = request.body.split("--#{boundary}", -1)
        assert_equal "", start
        assert_equal "--\r\n", finish
        headers, body = metadata.delete_prefix("\r\n").split("\r\n\r\n", 2)
        assert_match(/\AContent-Type: application\/json\b/i, headers)
        assert_equal({ "name" => NAME }, JSON.parse(body))
        assert_equal "\r\nContent-Type: application/octet-stream\r\n\r\n".b + PDF + "\r\n", media.b
        json(id: "new", name: NAME, size: PDF.bytesize.to_s)
      end
    with_sprite do
      assert_equal({ argument: "attachments", maxBytes: 5_000_000, maxTotalBytes: 5_000_000 },
        @conversation.tool(UPLOAD).declaration.fetch(:files))
      upload(PATH)
      assert_response :no_content
      args = { "attachments" => [ PATH ] }
      invoke(args)
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal({ "file_id" => "new", "name" => NAME, "size" => PDF.bytesize }, invoke(args)["result"])
      assert_nil @conversation.invocations.sole.approval
      assert_requested stub, times: 1
    end
  end

  test "Drive upload refuses an outside path or anything other than one attachment" do
    with_sprite do
      [ "/tmp/plan.pdf", "/home/agent-other/plan.pdf", "/home/agent/../plan.pdf" ].each_with_index do |path, i|
        upload(path)
        assert_response :unprocessable_content
        assert_match(/agent's home/i, invoke({ "attachments" => [ path ] }, call_id: "outside-#{i}").dig("result", "error"))
      end
      [ [], [ PATH, "/home/agent/other.pdf" ] ].each_with_index do |paths, i|
        assert_match(/invalid arguments/i, invoke({ "attachments" => paths }, call_id: "count-#{i}").dig("result", "error"))
      end
      assert_empty @conversation.uploads
    end
    assert_not_requested :post, %r{#{UPLOAD_URL}}
  end

  test "Drive upload keeps only the status of a Google refusal, which could echo the file" do
    sent = stub_request(:post, UPLOAD_URL).with(query: hash_including(uploadType: "multipart"))
      .to_return(status: 403, body: { error: { message: "Can't upload Synthetic plan" } }.to_json)

    result = @server.call_tool("upload_file", { files: [ [ "plan.pdf", PDF ] ] })
    assert_refusal result, /Google refused: 403/
    assert_not_includes result.to_json, "Synthetic plan"
    assert_requested sent, times: 1
  end

  test "read-only Drive scopes do not offer any write" do
    @server.update!(oauth_scope: "https://www.googleapis.com/auth/drive.readonly")

    assert_empty @server.listing.pluck("name") & %w[ rename_file upload_file create_folder move_file ]
    assert_empty %w[ search_files list_folder ] - @server.listing.pluck("name")
  end

  test "create_folder makes a Drive folder in My Drive's top level, or inside the folder given" do
    top = stub_request(:post, "#{DRIVE}/files").with(query: hash_including(supportsAllDrives: "true"), headers: authorization("drive-token"),
      body: { name: "Receipts", mimeType: FOLDER }).to_return(json(id: "d1", name: "Receipts", mimeType: FOLDER))
    inside = stub_request(:post, "#{DRIVE}/files").with(query: hash_including(supportsAllDrives: "true"), headers: authorization("drive-token"),
      body: { name: "2026", mimeType: FOLDER, parents: [ "d1" ] }).to_return(json(id: "d2", name: "2026", mimeType: FOLDER))

    assert_equal({ "file_id" => "d1", "name" => "Receipts", "type" => FOLDER }, @server.call_tool("create_folder", { name: "Receipts" })["structuredContent"])
    assert_equal({ "file_id" => "d2", "name" => "2026", "type" => FOLDER },
      @server.call_tool("create_folder", { name: "2026", parent_id: "d1" })["structuredContent"])
    assert_requested top, times: 1
    assert_requested inside, times: 1

    assert_refusal @server.call_tool("create_folder", { name: "" }), /name/
    assert_not_requested :post, "#{DRIVE}/files", body: { name: "", mimeType: FOLDER }
  end

  test "move_file puts a file in the folder given and takes it out of the one it was in" do
    parents = stub_request(:get, "#{DRIVE}/files/f1").with(query: { fields: "parents", supportsAllDrives: "true" }, headers: authorization("drive-token"))
      .to_return(json(parents: [ "old" ]))
    moved = stub_request(:patch, "#{DRIVE}/files/f1").with(query: hash_including({}), headers: authorization("drive-token")) { |request|
      values = request.uri.query_values
      values["addParents"] == "d1" && values["removeParents"] == "old" && values["supportsAllDrives"] == "true"
    }.to_return(json(id: "f1", name: "plan.pdf"))

    assert_equal({ "file_id" => "f1", "name" => "plan.pdf" }, @server.call_tool("move_file", { file_id: "f1", folder_id: "d1" })["structuredContent"])
    assert_requested parents, times: 1
    assert_requested moved, times: 1
  end

  test "move_file into the folder a file is already in removes nothing" do
    stub_request(:get, "#{DRIVE}/files/f1").with(query: { fields: "parents", supportsAllDrives: "true" }).to_return(json(parents: [ "d1" ]))
    kept = stub_request(:patch, "#{DRIVE}/files/f1").with(query: hash_including({})) { |request|
      values = request.uri.query_values
      values["addParents"] == "d1" && !values.key?("removeParents")
    }.to_return(json(id: "f1", name: "plan.pdf"))

    assert_equal "f1", @server.call_tool("move_file", { file_id: "f1", folder_id: "d1" }).dig("structuredContent", "file_id")
    assert_requested kept, times: 1
  end

  test "list_folder lists one folder's files that aren't in the trash, folders first, and My Drive's top level as root" do
    listed = stub_request(:get, "#{DRIVE}/files").with(query: hash_including({}), headers: authorization("drive-token")) { |request|
      values = request.uri.query_values
      values["q"] == "'d1' in parents and trashed = false" && values["pageSize"] == "50" && values["orderBy"] == "folder,name" &&
        values["supportsAllDrives"] == "true" && values["includeItemsFromAllDrives"] == "true" && values["pageToken"].nil?
    }.to_return(json(files: [ { id: "d2", name: "2026", mimeType: FOLDER }, { id: "f1", name: "plan.pdf", mimeType: "application/pdf" } ], nextPageToken: "p2"))
    top = stub_request(:get, "#{DRIVE}/files").with(query: hash_including({})) { |request|
      values = request.uri.query_values
      values["q"] == "'root' in parents and trashed = false" && values["pageSize"] == "10" && values["pageToken"] == "p1"
    }.to_return(json(files: []))

    result = @server.call_tool("list_folder", { folder_id: "d1" })["structuredContent"]
    assert_equal [ [ "d2", FOLDER ], [ "f1", "application/pdf" ] ], result["files"].map { it.values_at("file_id", "type") }
    assert_equal [ "d1", "p2" ], result.values_at("folder_id", "next_page_token")
    assert_equal [], @server.call_tool("list_folder", { folder_id: "root", page_size: 10, page_token: "p1" }).dig("structuredContent", "files")
    assert_requested listed, times: 1
    assert_requested top, times: 1
  end

  # An id goes into a Drive query (list_folder) and a path: only Drive's own id characters pass, so none can widen either.
  test "a file or folder id that isn't one is refused before Drive sees it" do
    [ "d1' or name contains '", "d1\\", "../d1", "d1/x", "d1 ", "d1\nx", "", "a" * 201, nil, 7, [ "d1" ] ].each do |bad|
      calls = [ [ "list_folder", { folder_id: bad } ], [ "move_file", { file_id: bad, folder_id: "d1" } ], [ "move_file", { file_id: "f1", folder_id: bad } ] ]
      calls << [ "create_folder", { name: "Receipts", parent_id: bad } ] unless bad.nil? || bad == ""
      calls.each do |name, arguments|
        assert_refusal @server.call_tool(name, arguments), /isn't a Drive id/
      end
    end
    assert_not_requested :any, /googleapis\.com/
  end

  private
    def connector(kind, gallery: McpServer.gallery_attributes(kind))
      @person.mcp_servers.create!(**gallery, name: kind, tools: [], refreshed_at: Time.current,
        oauth_tokens: { "access_token" => "#{kind}-token", "scope" => gallery.fetch(:oauth_scope), "expires_at" => 1.hour.from_now.to_i })
    end

    def rename(current_name, new_name, server: @server) = server.call_tool("rename_file", { current_name: current_name, new_name: new_name })

    def authorization(token) = { "Authorization" => "Bearer #{token}" }

    def search(query, page_token: nil, token: "drive-token", **response)
      stub_request(:get, "#{DRIVE}/files").with(query: hash_including({}), headers: authorization(token)) do |request|
        values = request.uri.query_values
        values["q"] == "trashed = false and #{query}" && values["pageToken"] == page_token &&
          %w[ nextPageToken incompleteSearch id name owners webViewLink ].all? { values.fetch("fields").include?(it) }
      end.to_return(json(response))
    end

    def patch(id, name, token: "drive-token")
      stub_request(:patch, "#{DRIVE}/files/#{id}").with(query: hash_including(supportsAllDrives: "true"), headers: authorization(token), body: { name: name })
    end

    def match(id, owner) = { id: id, name: "Plan", owners: [ { emailAddress: owner } ], webViewLink: "https://drive.google.com/open?id=#{id}" }

    def json(body) = { headers: { "Content-Type" => "application/json" }, body: body.to_json }

    def assert_refusal(result, message)
      assert result["isError"], result.inspect
      assert_match message, result.dig("content", 0, "text")
    end

    def with_sprite
      with_setting(:pi_durable, :computers, [ "sprites" ]) do
        @agent.create_computer!(provider: "sprites", state: "on")
        yield
      end
    end

    def upload(path)
      payload = invocation_payload(@conversation, tool: UPLOAD, arguments: {}).except(:arguments, :digest)
      post "/agent/uploads", params: payload.merge(path: path, bytes: Base64.strict_encode64(PDF)), headers: rails_bearer, as: :json
    end

    def invoke(args, call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool: UPLOAD, arguments: args, call_id: call_id), headers: rails_bearer, as: :json
      response.parsed_body
    end
end
