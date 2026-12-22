require "test_helper"
require_relative "../test_helpers/bluebubbles_test_helper"

class BluebubblesTest < ActiveSupport::TestCase
  include BluebubblesTestHelper

  setup { install_bluebubbles_settings }
  teardown { remove_bluebubbles_settings }

  test "chats come named from the Mac's contacts, and a query finds them by name, number or address" do
    stub_bluebubbles
    chats = DurableAssistants::Bluebubbles.chats
    assert_equal [ MAYA, FAMILY ], chats.map { it[:guid] }
    assert_equal({ guid: MAYA, name: "Maya Patel", group: false, participants: [ "Maya Patel <+14165550199>" ], last_at: "2025-11-09T14:53:20Z" }, chats.first)
    assert_equal [ "Maya Patel <+14165550199>", "Robin Lee <robin@example.com>" ], chats.last[:participants]

    assert_equal [ MAYA, FAMILY ], DurableAssistants::Bluebubbles.chats("maya").map { it[:guid] }
    assert_equal [ FAMILY ], DurableAssistants::Bluebubbles.chats("ROBIN@").map { it[:guid] }
    assert_equal [ FAMILY ], DurableAssistants::Bluebubbles.chats("family").map { it[:guid] }
    assert_equal [ MAYA, FAMILY ], DurableAssistants::Bluebubbles.chats("416-555-0199").map { it[:guid] }
    assert_empty DurableAssistants::Bluebubbles.chats("Sam")
  end

  test "a chat's name is kept for the person approving a send; one never listed is named by its GUID" do
    stub_bluebubbles
    assert_equal({ name: "a group chat not looked up (iMessage;+;chat999)", participants: [] }, DurableAssistants::Bluebubbles.label("iMessage;+;chat999"))
    assert_equal "+14165550199", DurableAssistants::Bluebubbles.label(MAYA)[:name]
    DurableAssistants::Bluebubbles.chats
    assert_equal({ name: "Family", participants: [ "Maya Patel <+14165550199>", "Robin Lee <robin@example.com>" ] }, DurableAssistants::Bluebubbles.label(FAMILY))
  end

  test "messages leave out reactions and system lines, and say who sent each" do
    stub_bluebubbles(messages: [
      bluebubbles_message("Lunch?", guid: "m2"),
      { guid: "r1", text: "Loved \"Lunch?\"", associatedMessageType: "love", isFromMe: true },
      { guid: "s1", text: "", isSystemMessage: true },
      bluebubbles_message("Sure", from_me: true, guid: "m1") ])
    page = DurableAssistants::Bluebubbles.messages(MAYA, limit: 30)
    assert_equal [ "m2", "m1" ], page[:messages].map { it[:guid] }
    assert_equal "Maya Patel <+14165550199>", page[:messages].first[:from]
    assert page[:messages].last[:from_me]
    assert_requested(:post, "#{BLUEBUBBLES}/api/v1/message/query", query: { password: "synthetic-mac-password" }) do
      JSON.parse(it.body).slice("chatGuid", "limit", "offset", "sort") == { "chatGuid" => MAYA, "limit" => 30, "offset" => 0, "sort" => "DESC" }
    end
  end

  test "a send is the message's GUID; refused before it went is an error, and anything uncertain is unknown" do
    sends = stub_bluebubbles
    assert_equal({ guid: "sent-1", delivered: true }, DurableAssistants::Bluebubbles.send_text(MAYA, "On my way."))
    assert_equal({ "chatGuid" => MAYA, "message" => "On my way.", "method" => "apple-script" }, sends.sole.except("tempGuid"))

    stub_bluebubbles(send: { status: 400, body: { message: "bad chat" }.to_json })
    assert_raises(DurableAssistants::Bluebubbles::Error) { DurableAssistants::Bluebubbles.send_text(MAYA, "Hi") }
    [ { status: 500, body: "{}" }, ->(_) { raise Net::ReadTimeout }, { guid: nil } ].each do |answer|
      stub_bluebubbles(send: answer)
      error = assert_raises(DurableAssistants::Bluebubbles::Unknown) { DurableAssistants::Bluebubbles.send_text(MAYA, "Hi") }
      assert_no_match(/password|synthetic|mac\.example/, error.message)
    end
  end

  test "a send Messages refused while finding the chat was not sent, and says why" do
    { "143:150: execution error: Messages got an error: Can't make any into type constant. (-1700)" => "Messages can't send to that chat's address",
      "88:120: execution error: Messages got an error: Can't get participant \"maya@example.com\" of account id \"X\". (-1728)" => "Messages has no such chat" }.each do |stderr, why|
      stub_bluebubbles(send: send_error(stderr))
      error = assert_raises(DurableAssistants::Bluebubbles::NotSent) { DurableAssistants::Bluebubbles.send_text(MAYA, "Hi") }
      assert_equal why, error.message
    end
  end

  test "a send error that doesn't prove nothing went is still unknown" do
    [ "execution error: Messages got an error: AppleEvent timed out. (-1712)",
      "execution error: Messages got an error: Something new. (-10000)",
      "Can't use the send message (fallback) script to text a group chat!" ].each do |stderr|
      stub_bluebubbles(send: send_error(stderr))
      assert_raises(DurableAssistants::Bluebubbles::Unknown) { DurableAssistants::Bluebubbles.send_text(MAYA, "Hi") }
    end
    stub_bluebubbles(send: { status: 500, body: { message: "Message sent with an error. See attached message", error: { message: "Message failed to send!" } }.to_json })
    assert_raises(DurableAssistants::Bluebubbles::Unknown) { DurableAssistants::Bluebubbles.send_text(MAYA, "Hi") }
  end

  test "a message lists each attachment's GUID, name and type, and an attachment comes by its GUID alone" do
    stub_bluebubbles(messages: [ bluebubbles_message("Look", guid: "m1").merge(attachments: [ { guid: PHOTO, transferName: "IMG_0001.HEIC", mimeType: "image/heic" } ]) ])
    assert_equal [ { guid: PHOTO, name: "IMG_0001.HEIC", type: "image/heic" } ], DurableAssistants::Bluebubbles.messages(MAYA, limit: 30)[:messages].sole[:attachments]

    stub_bluebubbles_attachment("photo-bytes")
    assert_equal({ guid: PHOTO, name: "IMG_0001.jpg", type: "image/jpeg", size: 11 }, DurableAssistants::Bluebubbles.attachment(PHOTO))
    assert_equal "photo-bytes", DurableAssistants::Bluebubbles.attachment_file(PHOTO).read
    assert_equal Encoding::BINARY, DurableAssistants::Bluebubbles.attachment_file(PHOTO).read.encoding
    assert_equal "at_0_#{PHOTO}", DurableAssistants::Bluebubbles.send(:url, DurableAssistants::Bluebubbles::ATTACHMENT, guid: "at_0_#{PHOTO}").path.split("/").last

    [ "../../server/restart", "/Users/someone/Library/Messages/Attachments/a.heic", "#{PHOTO}/../x", "#{PHOTO}?original=false", "" ].each do |guid|
      assert_raises(DurableAssistants::Bluebubbles::Error, guid) { DurableAssistants::Bluebubbles.attachment(guid) }
      assert_raises(DurableAssistants::Bluebubbles::Error, guid) { DurableAssistants::Bluebubbles.attachment_file(guid) }
    end
  end

  test "an attachment over 25 MB comes whole, and one BlueBubbles won't give is an error that names no URL" do
    stub_bluebubbles_attachment("x" * 30.megabytes)
    assert_equal 30.megabytes, DurableAssistants::Bluebubbles.attachment_file(PHOTO).size

    stub_request(:get, %r{/api/v1/attachment/}).to_return(status: 404, body: { message: "not found" }.to_json)
    [ -> { DurableAssistants::Bluebubbles.attachment(PHOTO) }, -> { DurableAssistants::Bluebubbles.attachment_file(PHOTO) } ].each do |ask|
      assert_equal "BlueBubbles answered HTTP 404", assert_raises(DurableAssistants::Bluebubbles::Error) { ask.call }.message
    end
    stub_request(:get, %r{/api/v1/attachment/}).to_timeout
    error = assert_raises(DurableAssistants::Bluebubbles::Error) { DurableAssistants::Bluebubbles.attachment_file(PHOTO) }
    assert_no_match(/password|synthetic|mac\.example/, error.message)
  end

  # The password opens every message on the Mac, and BlueBubbles takes it only
  # in a URL: so nothing but this file holds it, it asks for five things, and
  # no error it raises repeats the URL.
  test "it asks BlueBubbles for chats, messages, contacts, an attachment and one send, and is the only code that can ask" do
    assert_equal %w[ /api/v1/chat/query /api/v1/chat/new /api/v1/message/query /api/v1/contact /api/v1/message/text /api/v1/attachment/%s /api/v1/attachment/%s/download ],
      DurableAssistants::Bluebubbles::PATHS
    %w[ /api/v1/chat/iMessage;-;+1/leave /api/v1/server/restart /api/v1/message/attachment ].each do |path|
      assert_raises(ArgumentError) { DurableAssistants::Bluebubbles.send(:request, path) }
    end
    assert_raises(ArgumentError) { DurableAssistants::Bluebubbles.send(:request, DurableAssistants::Bluebubbles::SEND, {}) }
    assert_raises(NoMethodError) { DurableAssistants::Bluebubbles.request(DurableAssistants::Bluebubbles::CHATS) }

    stub_request(:any, /mac\.example\.com/).to_timeout
    error = assert_raises(DurableAssistants::Bluebubbles::Error) { DurableAssistants::Bluebubbles.chats }
    assert_equal "BlueBubbles didn't answer (OpenTimeout)", error.message

    callers = Dir[Rails.root.join("{app,lib,config,agent}/**/*.{rb,mjs,js,yml,erb}")].reject { it.include?("node_modules") }
      .select { File.read(it).match?(/:bluebubbles, :password|setting\(:password\)/) }
    assert_equal [ "config/bluebubbles.yml", "lib/durable_assistants/bluebubbles.rb", "lib/durable_assistants/voipms.rb" ], callers.map { it.delete_prefix("#{Rails.root}/") }.sort
  end

  test "non-JSON response reports JSON::ParserError without quoting raw body and raises Bluebubbles::Error" do
    stub_bluebubbles
    stub_request(:post, "#{BLUEBUBBLES}/api/v1/chat/query")
      .with(query: { password: "synthetic-mac-password" })
      .to_return(status: 502, body: "<html>bad bb-secret-1</html>")

    report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Bluebubbles::Error) do
        DurableAssistants::Bluebubbles.chats
      end
    end

    assert report.handled
    assert_not_includes report.inspect, "bb-secret-1"
  end

  test "unexpected JSON.parse failure propagates out of Bluebubbles.request" do
    stub_bluebubbles
    stub_request(:post, "#{BLUEBUBBLES}/api/v1/chat/query")
      .with(query: { password: "synthetic-mac-password" })
      .to_return(status: 200, body: "trigger-bug")
    singleton = JSON.singleton_class
    singleton.alias_method :original_parse_for_bluebubbles_test, :parse
    singleton.define_method(:parse) do |source, **opts|
      raise NoMethodError, "unexpected parse failure" if source == "trigger-bug"
      original_parse_for_bluebubbles_test(source, **opts)
    end

    assert_raises(NoMethodError) { DurableAssistants::Bluebubbles.chats }
  ensure
    if singleton.method_defined?(:original_parse_for_bluebubbles_test)
      singleton.alias_method :parse, :original_parse_for_bluebubbles_test
      singleton.remove_method :original_parse_for_bluebubbles_test
    end
  end

  test "create_chat posts apple-script chat/new" do
    bb, n = DurableAssistants::Bluebubbles, "+155501"; call = ->(**k) { bb.create_chat(n, "Hi", **k) }
    assert_raises(ArgumentError) { bb.send(:request, bb::CHAT_NEW, {}) }
    reqs = stub_chat_new
    assert_equal({ chat_guid: "iMessage;-;#{n}", guid: "c1", delivered: true }, call.call(service: "iMessage"))
    assert_equal [ [ n ], "Hi", "apple-script", "iMessage" ], reqs.sole.values_at("addresses", "message", "method", "service")
    assert_match(/\Aagent-/, reqs.sole["tempGuid"])
    assert_raises(ArgumentError) { call.call(service: "any") }
    stub_chat_new(status: 500, body: { error: { message: "Private API is not enabled!" } }.to_json)
    err = assert_raises(bb::PrivateApiOff) { call.call }
    assert_kind_of bb::NotSent, err; assert_match(/Private API/i, err.message); assert_no_match(/password|synthetic|mac\.example/, err.message)
    stub_chat_new(guid: "c2", error: 22); assert_raises(bb::Error) { call.call }
    stub_chat_new(error: 0); assert_raises(bb::Unknown) { call.call }
    stub_chat_new(->(_) { raise Net::ReadTimeout }); assert_raises(bb::Unknown) { call.call }
  end
end
