require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/mcp_test_helper"

# A file a connector's answer links to (McpServer::LinkedFile): the whole
# download has one deadline, not only each read, so a server that trickles
# bytes can't hold the request forever; and no ambient HTTP proxy is
# followed, so the pinned address (McpServer::Address) is where it goes.
class McpServer::LinkedFileTest < ActiveSupport::TestCase
  include AgentTestHelper
  include McpTestHelper

  ORIGIN = "https://mcp.example.test".freeze
  LINK = "#{ORIGIN}/files/report.zip".freeze
  DEFAULT_RESOLVER = McpServer::Address.resolver

  setup do
    @server = create_mcp_server(create_user.agents.sole)
    @now = 0.0
  end

  test "a file still coming when the deadline passes stops with its own error, which the sidecar hears as the connector's" do
    stub_request(:get, LINK).to_return(body: ->(_request) { @now += McpServer::LinkedFile::DEADLINE + 1; "PK" })

    failure = assert_raises(McpServer::LinkedFile::TooSlow) { linked_file.download(LINK) }
    assert_kind_of McpServer::Unreachable, failure, "Sidecar::FilesController answers it as the connector's"
    assert_match(/still sending the file after #{McpServer::LinkedFile::DEADLINE} seconds/, failure.message)
  end

  test "a file whole before the deadline is kept, however long it took" do
    stub_request(:get, LINK).to_return(body: ->(_request) { @now += McpServer::LinkedFile::DEADLINE - 1; "PK" })

    assert_equal "PK", linked_file.download(LINK).read
  end

  test "a read cut short at the deadline is the deadline's error; a read that times out sooner is any unreachable server's" do
    stub_request(:get, LINK).to_return(->(_request) { @now += McpServer::LinkedFile::DEADLINE + 1; raise Net::ReadTimeout })
    assert_raises(McpServer::LinkedFile::TooSlow) { linked_file.download(LINK) }

    stub_request(:get, LINK).to_timeout
    failure = assert_raises(McpServer::Unreachable) { linked_file.download(LINK) }
    assert_not_kind_of McpServer::LinkedFile::TooSlow, failure
  end

  test "outside development the address lookup counts toward the deadline: past it, the file isn't asked for" do
    original, Rails.env = Rails.env, "production"
    McpServer::Address.resolver = ->(_host) { @now += McpServer::LinkedFile::DEADLINE + 1; [ "203.0.113.10" ] }
    bytes = stub_request(:get, LINK).to_return(body: "PK")

    assert_raises(McpServer::LinkedFile::TooSlow) { linked_file.download(LINK) }
    assert_not_requested bytes
  ensure
    Rails.env = original
    McpServer::Address.resolver = DEFAULT_RESOLVER
  end

  # Net::HTTP follows http_proxy from the environment unless told not to, and
  # through a proxy the pinned address is never used: the proxy looks the name up again.
  test "outside development an http_proxy in the environment is not followed: the file comes from the pinned address" do
    origin, proxy = TCPServer.new("127.0.0.1", 0), TCPServer.new("127.0.0.1", 0)
    seen = Thread.new { answer(origin, "PK") }
    proxied = false
    via_proxy = Thread.new { proxy.accept.then { proxied = true; answer_on(it, "proxied") } }
    link = "http://mcp.example.test:#{origin.addr[1]}/files/report.zip"
    @server.update_columns(url: "http://mcp.example.test:#{origin.addr[1]}/mcp")
    environment = ENV.to_h.slice("http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")
    ENV.update("http_proxy" => "http://127.0.0.1:#{proxy.addr[1]}", "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil)
    original, Rails.env = Rails.env, "production"
    McpServer::Address.resolver = ->(_host) { [ "127.0.0.1" ] }
    McpServer::Address.singleton_class.alias_method :checked_internal?, :internal?
    McpServer::Address.define_singleton_method(:internal?) { |_address| false }
    WebMock.disable!

    assert_equal "PK", McpServer::LinkedFile.new(@server).download(link).read
    assert_match(/\AGET \/files\/report\.zip HTTP.*^Host: mcp\.example\.test/mi, seen.value)
    assert_not proxied, "nothing reached the proxy"
  ensure
    WebMock.enable!
    McpServer::Address.singleton_class.alias_method :internal?, :checked_internal? if McpServer::Address.respond_to?(:checked_internal?)
    McpServer::Address.resolver = DEFAULT_RESOLVER
    Rails.env = original if original
    ENV.update(%w[ http_proxy HTTP_PROXY no_proxy NO_PROXY ].index_with { environment&.[](it) }) if environment
    via_proxy&.kill
    [ origin, proxy ].each { it&.close }
  end

  private
    def linked_file = McpServer::LinkedFile.new(@server, clock: -> { @now })

    def answer(listener, body) = answer_on(listener.accept, body)

    def answer_on(connection, body)
      head = connection.readpartial(4096)
      connection.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      connection.close
      head
    end
end
