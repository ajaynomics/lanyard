require "test_helper"
require "net/imap"
require_relative "test_helpers/hung_imap_test_helper"
require_relative "test_helpers/imap_server_test_helper"

# A connect the hung IMAP server's name refused, as one did on e72107fb's
# SQLite leg (#764, docs/flaky-tests.md), fails its test saying what that
# server was doing then: whether it still listened, whether its accept thread
# was alive, and how many connections it had taken.
class HungImapTestHelperTest < ActiveSupport::TestCase
  include HungImapTestHelper, ImapServerTestHelper

  NAME = "imap.mail.example.com"

  test "a refused connect to its name fails the test with whether it listened, its accept thread and what it took" do
    failure = assert_raises(Minitest::Assertion) do
      against_hung_imap(NAME, :before_tls, original_new: Net::IMAP.method(:new)) do |server|
        Socket.tcp(NAME, server.port).close
        assert_raises(Errno::ECONNREFUSED) { Socket.tcp(NAME, closed_port) }
      end
    end

    assert_match(/\AA connect to #{NAME}:\d+ was refused; the hung server on port \d+ was listening: yes, its accept thread alive: yes, connections accepted: \d+\z/,
      failure.message)
  end

  test "so does a refused connect to the working IMAP server's name, once it stops" do
    server = start_imap(NAME, "INBOX" => nil)
    Socket.tcp(NAME, server.port).close
    assert_raises(Errno::ECONNREFUSED) { Socket.tcp(NAME, closed_port) }
    failure = assert_raises(Minitest::Assertion) { stop_imap }

    assert_match(/\AA connect to #{NAME}:\d+ was refused; the hung server on port \d+ was listening: yes, its accept thread alive: yes, connections accepted: \d+\z/,
      failure.message)
  end

  test "a hung server whose connects all go through fails nothing" do
    taken = against_hung_imap(NAME, :before_tls, original_new: Net::IMAP.method(:new)) do |server|
      Socket.tcp(NAME, server.port).close
      :taken
    end

    assert_equal :taken, taken
  end

  private
    # A port nothing listens on: bound, then let go.
    def closed_port = TCPServer.open("127.0.0.1", 0) { it.addr[1] }
end
