require "test_helper"
require "net/imap"

class EmailNilBodyTest < ActiveSupport::TestCase
  class FlagsBox
    attr_reader :fetched

    def initialize(responses_by_uid, validity: 7)
      @responses = responses_by_uid
      @validity = validity
      @fetched = []
    end

    def login(_user, _password) = nil
    def examine(_folder) = nil
    def disconnect = nil

    def responses(name)
      yield({ "UIDVALIDITY" => [ @validity ] }.fetch(name, []))
    end

    def uid_search(_keys) = @responses.keys.sort

    def uid_fetch(uids, part)
      @fetched << [ uids, part ]
      Array(uids).flat_map do |uid|
        entries = @responses.fetch(uid)
        (entries.is_a?(Array) ? entries : [ entries ]).map { Struct.new(:attr).new(it) }
      end
    end
  end

  setup do
    @original_new = Net::IMAP.method(:new)
  end

  teardown do
    Net::IMAP.define_singleton_method(:new, @original_new)
  end

  test "flags-only response twice yields nil after retrying once and reads subsequent mail without logging folder name" do
    box = FlagsBox.new({
      3 => { "UID" => 3, "FLAGS" => [ :Seen ] },
      4 => { "UID" => 4, "BODY[]" => "Subject: OK\r\n\r\nhello" }
    })
    Net::IMAP.define_singleton_method(:new) { |*, **| box }

    received = []
    output = StringIO.new
    previous = Rails.logger
    Rails.logger = ActiveSupport::BroadcastLogger.new(previous, ActiveSupport::Logger.new(output).tap { it.level = :debug })
    begin
      validity, last = DurableAssistants::Email.fetch(
        after: 2,
        validity: 7,
        mailbox: DurableAssistants::Email::Mailbox.new(host: "imap.example.test", port: 993, user_name: "u", password: "p"),
        folder: "ConfidentialLabel"
      ) { |current, uid, raw| received << [ current, uid, raw ] }
      assert_equal [ 7, 4 ], [ validity, last ]
    ensure
      Rails.logger = previous
    end

    assert_equal [ [ 7, 3, nil ], [ 7, 4, "Subject: OK\r\n\r\nhello" ] ], received
    assert_equal [ [ [ 3, 4 ], "BODY.PEEK[]" ], [ [ 3 ], "BODY.PEEK[]" ] ], box.fetched
    assert_not_includes output.string, "ConfidentialLabel"
  end

  test "blank body twice yields nil after retrying once" do
    box = FlagsBox.new({
      3 => { "UID" => 3, "BODY[]" => "" },
      4 => { "UID" => 4, "BODY[]" => "Subject: OK\r\n\r\nhello" }
    })
    Net::IMAP.define_singleton_method(:new) { |*, **| box }

    received = []
    validity, last = DurableAssistants::Email.fetch(
      after: 2,
      validity: 7,
      mailbox: DurableAssistants::Email::Mailbox.new(host: "imap.example.test", port: 993, user_name: "u", password: "p")
    ) { |current, uid, raw| received << [ current, uid, raw ] }

    assert_equal [ 7, 4 ], [ validity, last ]
    assert_equal [ [ 7, 3, nil ], [ 7, 4, "Subject: OK\r\n\r\nhello" ] ], received
    assert_equal [ [ [ 3, 4 ], "BODY.PEEK[]" ], [ [ 3 ], "BODY.PEEK[]" ] ], box.fetched
  end

  test "body followed by flags-only entry for the same UID yields body once" do
    box = FlagsBox.new({
      3 => [ { "UID" => 3, "BODY[]" => "Subject: Flagged\r\n\r\nhi" }, { "UID" => 3, "FLAGS" => [ :Seen ] } ]
    })
    Net::IMAP.define_singleton_method(:new) { |*, **| box }

    received = []
    validity, last = DurableAssistants::Email.fetch(
      after: 2,
      validity: 7,
      mailbox: DurableAssistants::Email::Mailbox.new(host: "imap.example.test", port: 993, user_name: "u", password: "p")
    ) { |current, uid, raw| received << [ current, uid, raw ] }

    assert_equal [ 7, 3 ], [ validity, last ]
    assert_equal [ [ 7, 3, "Subject: Flagged\r\n\r\nhi" ] ], received
    assert_equal 1, box.fetched.size
  end
end
