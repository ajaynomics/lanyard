require "test_helper"

class TelegramBot::UpdateTest < ActiveSupport::TestCase
  test "sent_at parses integer dates, returns nil on invalid values, and lets unexpected errors raise" do
    assert_equal Time.at(1_700_000_000), TelegramBot::Update.new("date" => 1_700_000_000).sent_at
    assert_nil TelegramBot::Update.new("date" => "not-a-date").sent_at
    assert_nil TelegramBot::Update.new("date" => nil).sent_at

    orig = Time.method(:at)
    Time.define_singleton_method(:at) { |*| raise RuntimeError, "clock bug" }
    error = assert_raises(RuntimeError) { TelegramBot::Update.new("date" => 1_700_000_000).sent_at }
    assert_equal "clock bug", error.message
  ensure
    Time.define_singleton_method(:at, orig) if orig
  end

  test "entity_words reports encoding errors while returning empty" do
    update = TelegramBot::Update.new(
      "text" => "@bot \xFF".b,
      "entities" => [ { "type" => "mention", "offset" => 0, "length" => 4 } ])

    report = assert_error_reported(EncodingError) do
      assert_equal false, update.mentions?("bot")
    end

    assert report.handled?
  end

  test "chat_id, message_id, direct?, chat_name, chat_label, and sender cover private and group messages" do
    private_update = TelegramBot::Update.new(
      "message_id" => 12,
      "chat" => { "id" => 42, "type" => "private" },
      "from" => { "first_name" => "  Pat  ", "last_name" => "Lee " },
      "text" => "hello"
    )
    assert_equal 42, private_update.chat_id
    assert_equal 12, private_update.message_id
    assert private_update.direct?
    assert_equal "Pat Lee", private_update.sender
    assert_equal "a direct message", private_update.chat_name
    assert_equal "Pat Lee (direct message)", private_update.chat_label

    long_title = "  Ops   " + ("x" * (TelegramBot::CHAT_NAME + 20))
    group_update = TelegramBot::Update.new(
      "message_id" => 13,
      "chat" => { "id" => -100, "type" => "supergroup", "title" => long_title },
      "from" => { "username" => "ops_user" },
      "text" => "ping"
    )
    assert_not group_update.direct?
    assert_equal long_title.squish.truncate(TelegramBot::CHAT_NAME), group_update.chat_name
    assert_equal group_update.chat_name, group_update.chat_label
    assert_equal "ops_user", group_update.sender

    anonymous_group = TelegramBot::Update.new("chat" => { "id" => -200, "type" => "group" }, "from" => "unexpected")
    assert_equal "a group", anonymous_group.chat_name
    assert_equal "someone", anonymous_group.sender
    assert anonymous_group.empty?
  end

  test "to? matches direct chats, UTF-16 mentions, text_mentions, caption mentions, and bot replies" do
    dm = TelegramBot::Update.new("chat" => { "id" => 1, "type" => "private" }, "text" => "hi")
    assert dm.to?("")
    assert dm.to?("helper_bot")

    group = { "id" => -10, "type" => "group" }
    emoji_text = "👋 @Helper_Bot check"
    # 👋 is 2 UTF-16 code units + 1 space = offset 3, "@Helper_Bot" = length 11
    mention = TelegramBot::Update.new(
      "chat" => group,
      "text" => emoji_text,
      "entities" => [ "ignored", { "type" => "mention", "offset" => 3, "length" => 11 } ]
    )
    assert mention.to?("helper_bot")
    assert_not mention.to?("other_bot")
    assert_not mention.to?("")

    bad_offset = TelegramBot::Update.new(
      "chat" => group,
      "text" => "@helper_bot",
      "entities" => [ { "type" => "mention", "offset" => -1, "length" => 11 } ]
    )
    assert_not bad_offset.to?("helper_bot")

    caption_mention = TelegramBot::Update.new(
      "chat" => group,
      "caption" => "look @helper_bot",
      "caption_entities" => [ { "type" => "text_mention", "user" => { "username" => "Helper_Bot" } } ]
    )
    assert caption_mention.to?("helper_bot")
    assert_equal "look @helper_bot", caption_mention.words
    assert_not caption_mention.empty?

    reply_to_bot = TelegramBot::Update.new(
      "chat" => group,
      "text" => "thanks",
      "reply_to_message" => { "from" => { "is_bot" => true, "username" => "Helper_Bot" } }
    )
    assert reply_to_bot.answers?("helper_bot")
    assert reply_to_bot.to?("helper_bot")

    reply_to_human = TelegramBot::Update.new(
      "chat" => group,
      "text" => "thanks",
      "reply_to_message" => { "from" => { "is_bot" => false, "username" => "helper_bot" } }
    )
    assert_not reply_to_human.answers?("helper_bot")
    assert_not reply_to_human.to?("helper_bot")
  end

  test "files picks the largest photo, sanitizes names, drops invalid file_ids, and lists each by its handle, never its file id" do
    plain = TelegramBot::Update.new("chat" => { "id" => 1, "type" => "private" }, "text" => "just words")
    assert_equal "just words", plain.text
    assert_equal 0, plain.files.size

    update = TelegramBot::Update.new(
      "chat" => { "id" => 1, "type" => "private" },
      "caption" => "see attached",
      "photo" => [
        { "file_id" => "small_photo_1", "file_size" => 100 },
        { "file_id" => "large_photo_2", "file_size" => 2_048 }
      ],
      "document" => { "file_id" => "doc_file_3", "file_name" => "../evil/report.pdf", "mime_type" => "application/pdf", "file_size" => 4_096 },
      "voice" => { "file_id" => "bad id with spaces", "file_size" => 512 }
    )

    assert_equal 2, update.files.size
    assert_equal({ id: "large_photo_2", name: "photo.jpg", type: "image/jpeg", size: 2_048 }, update.files.first)
    assert_equal({ id: "doc_file_3", name: "report.pdf", type: "application/pdf", size: 4_096 }, update.files.second)
    assert_equal %w[ large_photo_2 doc_file_3 ], update.file_ids
    text = update.text(message_id: 7)
    assert_includes text, "see attached\n\nAttached, not yet saved:\n"
    assert_includes text, "- photo.jpg (image/jpeg, 2 KB), file #{TelegramMessage.file_handle(7, 0)}"
    assert_includes text, "- report.pdf (application/pdf, 4 KB), file #{TelegramMessage.file_handle(7, 1)}"
    assert_includes text, "use telegram_file with its file handle."
    # A raw Telegram file id never reaches the text, kept or not.
    [ text, update.text ].each { |shown| assert_no_match(/large_photo_2|doc_file_3/, shown) }
  end
end
