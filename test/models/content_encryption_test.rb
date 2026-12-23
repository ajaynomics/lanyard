require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# This release reads content a later release seals, but writes it as
# plaintext (EncryptsContent). "Sealed" here means what that release writes:
# the attribute's own scheme through a plain Active Record encryptor.
class ContentEncryptionTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Content each model declares, and a value of it. Listed as each is declared.
  SAMPLES = {
    Agent::CalendarServer => { url: "https://calendar.example.test/private/", pinned_collections: [ "https://calendar.example.test/events/" ] },
    Agent::GmailInbox::Receipt => { mailbox: "inbox@example.test" },
    Agent::GmailInbox => { mailbox: "inbox@example.test" },
    Agent::MailAccount => { address: "mail@example.test", display_name: "Test Sender", forced_bcc: "copy@example.test", inbox_error: "Synthetic inbox detail" },
    Agent::Revision => { instructions: "Old instructions", skills: [ { "body" => "Old skill" } ], prompts: [ { "body" => "Old prompt" } ] },
    Agent => { instructions: "Private instructions", title: "Test Analyst", caldav_username: "private@example.test", phone_number: "2025550123",
      intake: { "day_one" => "Private day one" } },
    Answer => { selections: [ "My choice" ], text: "My explanation" },
    ApprovalPhone => { number: "6045550199" },
    CampfireBot => { rooms: { "2" => "Test room" }, token: "made-up-webhook-token" },
    Computer => { ssh_user: "private-login", ssh_browser_relay_user: "private-relay" },
    ConcourseAgent => { check_error: "Synthetic network detail" },
    Conversation::Submission => { receipt: { "detail" => "Synthetic receipt" } },
    Conversation => { title: "Private thread title" },
    Dispatch => { sender: "sender@example.test" },
    Document::Version => { body: "Écrire 🐈" },
    Document => { title: "Private canvas title" },
    Helper => { task: "Private task", answer: "Private answer", calls: [ { "text" => "Private result" } ], messages: [ { "text" => "Private message" } ] },
    Invocation => { result: { "text" => "Private result" }, preview: { "to" => "recipient@example.test" } },
    McpServer => { tools: [ { "description" => "Private tool" } ], refresh_error: "Synthetic connector detail", args: [ "--private" ],
      oauth_state: "made-up-oauth-state", url: "https://connector.example.test/private", command: "example-private-command" },
    Note => { key: "private-note" },
    MemoryLine => { key: "private-memory" },
    PaymentRequest => { payee: "Test payee", checkout_url: "https://checkout.example.test/private", reason: "Private reason",
      approval_url: "https://checkout.example.test/approve", decided_by: "Test person", failure: "Synthetic payment detail" },
    Prompt => { description: "Private description", body: "Private prompt" },
    Push::Device => { token: "ab" * 32 },
    Push::Subscription => { endpoint: "https://push.example.test/private", p256dh_key: "made-up-public-key", auth_key: "made-up-auth" },
    Routine => { prompt: "Private routine" },
    SavedSignInGrant => { item_name: "Private sign-in title" },
    PhoneNumberOrder => { number: "2025550123" },
    Share => { text: "Private share" },
    SignInLink => { name: "Private sign-in title", address: "https://private.example.test/login" },
    Skill::BundledFile => { content: "script\x00\xFF".b },
    Skill => { description: "Private résumé", body: "Private skill" },
    TelegramBot => { chats: { "-123" => "Private chat" } },
    TelegramMessage => { files: [ "BQACAgQAAx0-made-up-file-id-0123456789abcdef" ] },
    User => { name: "Test person" },
    Workflow::Step => { task: "Private task", context: "Private context", answer: "Private answer", reason: "Private reason" },
    Workflow => { name: "Private workflow", steps: [ { "task" => "Private step" } ], context: "Private context" },
    Workspace::ApprovalChange => { alias_email: "shared-actor@example.test" },
    Workspace::Import => { report: { "owner" => "person@example.test" } },
    Workspace::InstallConnector => { url: "https://office.example.test/private" },
    Workspace::MailDomain => { inbox_error: "Synthetic mail detail" },
    Workspace::Membership => { phone_number: "2025550124" },
    Workspace::Proposal => { instructions: "Proposed instructions" },
    Workspace::Revision => { instructions: "Historical instructions" },
    Workspace => { campfire_url: "https://chat.example.test/private", instructions: "Shared instructions" }
  }.freeze

  # Bodies of what a person and their assistant say, by message, email, text,
  # Telegram and note: sealed on every write, and still read as plaintext from
  # a row written before or by a process on the release before, which writes
  # plaintext.
  SEALED_CONTENT = {
    Message => { content: "Private message", thinking: "Private reasoning", calls: [ { "text" => "Private output" } ], sender: "Message sender" },
    Note => { body: "Remember this" },
    MemoryLine => { body: "Remember this too" },
    TelegramMessage => { sender: "Test sender", text: "Private Telegram message" }
  }.freeze

  # Sealed before content encryption, and still sealed on every write.
  CREDENTIALS = {
    Agent => { passbolt_private_key: "made-up-private-key", passbolt_passphrase: "made-up-passphrase", caldav_password: "made-up-caldav-password" },
    ApprovalPhone => { code: "123456" },
    ApprovalText => { code: "1234" },
    CampfireBot => { bot_key: "made-up-bot-key" },
    ConcourseAgent => { client_secret: "made-up-client-secret", push_token: "made-up-push-token" },
    Conversation::Submission => { payload: "made-up-payload" },
    Credential => { secret: { "key" => "sk-proj-made-up-for-tests-only-0123" } },
    GoogleAccountStart => { issued_email: "person@example.test" },
    McpServer => { token: "made-up-token", headers: { "X-Key" => "made-up" }, oauth_client: { "client_id" => "made-up" },
      oauth_tokens: { "access_token" => "made-up" }, oauth_pending: { "verifier" => "made-up" }, env: { "KEY" => "made-up" },
      gmail_grant: { "granted_at" => "2026-11-01" } },
    SignInLink => { files: [ { "name" => "made-up.pdf", "type" => "application/pdf", "size" => 7, "data" => "bWFkZS11cA==" } ] },
    TelegramBot => { webhook_secret: "made-up-secret" },
    User => { link_session: { "marker" => "made-up" } },
    Workspace::InstallConnector => { api_key: "made-up-api-key" },
    Workspace => { passbolt_private_key: "made-up-private-key", passbolt_passphrase: "made-up-passphrase" }
  }.freeze

  # Sealed before content encryption too, and already readable as plaintext then.
  REPLY_GRANTS = { GmailReplyGrant => { address: "reply@example.test" }, Invocation => { gmail_reply_grant_address: "reply@example.test" } }.freeze

  PROTECTED_CONTENT = {
    Agent::VoiceCall::Report => { transcript: "Synthetic caller words", summary: "Synthetic call summary",
      diagnostics: { "generations" => { "41" => { "speech" => [ 42, 1 ] } } } },
    Invocation => { saved_sign_in_check: { "challenge" => "ab" * 32 } },
    OutboundCall => { purpose: "Synthetic call purpose", transcript: [ { "at" => 0, "speaker" => "other", "words" => "Synthetic words" } ] },
    Voicemail => { from_number: "4165550123", transcript: "Synthetic voicemail transcript" }
  }.freeze

  # A model declaring content, as the models do once each is listed above.
  # Not an ApplicationRecord, so the checks that walk every model leave it out.
  class Probe < ActiveRecord::Base
    include EncryptsContent

    self.table_name = "notes"
    encrypts_content :body
    encrypts_content :key, deterministic: true
  end

  test "every encrypted attribute is listed in the encryption inventory" do
    Rails.application.eager_load!
    declared = ApplicationRecord.descendants.select { it.base_class == it && it.encrypted_attributes.present? }
      .to_h { [ it.name, it.encrypted_attributes.map(&:to_s).sort ] }
    listed = [ SAMPLES, SEALED_CONTENT, CREDENTIALS, REPLY_GRANTS, PROTECTED_CONTENT ].flat_map(&:to_a).group_by(&:first)
      .to_h { |model, entries| [ model.name, entries.flat_map { it.last.keys }.map(&:to_s).sort ] }
    assert_equal listed.sort.to_h, declared.sort.to_h
  end

  # Declared after the attribute's normalizes, so encryption wraps it: an exact
  # lookup then tries the sealed forms as well as the plaintext.
  test "content is encrypted outermost, after any normalizing" do
    SAMPLES.each do |model, samples|
      samples.each_key { assert_kind_of ActiveRecord::Encryption::EncryptedAttributeType, model.type_for_attribute(it.to_s), "#{model}.#{it}" }
    end
  end

  test "content is written as plaintext; what a sealing release wrote reads back, is found by its exact value, and saves as plaintext" do
    agent = create_user.agents.sole
    plain = Probe.create!(agent_id: agent.id, key: "plain-key", body: "Plain words")
    assert_plaintext "Plain words", plain, :body
    assert_plaintext "plain-key", plain, :key

    sealed = Probe.create!(agent_id: agent.id, key: "made-up", body: "made-up")
    store(sealed, :key, seal(Probe, :key, "sealed-key"))
    store(sealed, :body, seal(Probe, :body, "Sealed words"))
    assert_equal [ "sealed-key", "Sealed words" ], sealed.reload.values_at(:key, :body)
    assert_equal [ sealed ], Probe.where(key: "sealed-key").to_a
    assert_equal plain, Probe.find_by(key: "plain-key")

    sealed.update!(body: "Saved again")
    assert_plaintext "Saved again", sealed, :body
  end

  SAMPLES.each do |model, samples|
    test "#{model} writes its content as plaintext and reads it back" do
      record = example(model)
      samples.each do |column, value|
        assert_plaintext value, record, column
        assert_equal value, record.reload[column], column
      end
    end

    test "#{model} reads content a sealing release wrote, and saving it writes plaintext" do
      record = example(model)
      samples.each { |column, value| store(record, column, seal(model, column, value)) }
      record.reload
      samples.each do |column, value|
        assert sealed?(raw(record, column)), "#{model}.#{column} was sealed"
        assert_equal value, record[column], column
        record.public_send("#{column}_will_change!")
      end
      next if record.readonly? # a memory line is never saved again
      record.save!(validate: false)
      samples.each { |column, value| assert_plaintext value, record, column }
    end
  end

  SEALED_CONTENT.each do |model, samples|
    test "#{model} seals its bodies, reads a plaintext row from before, and seals it when saved again" do
      record = example(model)
      samples.each do |column, value|
        assert sealed?(raw(record, column)), "#{model}.#{column} is stored sealed"
        assert encryption(model, column).support_unencrypted_data?, "#{model}.#{column} still reads plaintext"
        assert_equal value, record.reload[column], column
      end

      samples.each { |column, value| store(record, column, value.is_a?(String) ? value : value.to_json) }
      record.reload
      samples.each do |column, value|
        assert_equal value, record[column], column
        record.public_send("#{column}_will_change!")
      end
      next if record.readonly? # a memory line is never saved again
      record.save!(validate: false)
      samples.each { |column, value| assert sealed?(raw(record, column)), "#{model}.#{column} is sealed when saved again" }
    end
  end

  test "credentials stay sealed and refuse plaintext, as before content encryption" do
    CREDENTIALS.each do |model, samples|
      record = example(model)
      samples.each do |column, value|
        assert sealed?(raw(record, column)), "#{model}.#{column} is sealed"
        assert_not encryption(model, column).support_unencrypted_data?, "#{model}.#{column} must not read plaintext"
        assert_equal value, record.reload[column], column
      end
    end
    REPLY_GRANTS.each do |model, samples|
      record = example(model)
      samples.each { |column, value| assert sealed?(raw(record, column)), "#{model}.#{column} is sealed" }
    end
  end

  test "compressed text, JSON and binary values a sealing release wrote read back" do
    long = "Private words that repeat across a long message. " * 8
    logo = "\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01".b * 40
    { [ Message, :content ] => long, [ Invocation, :result ] => { "text" => long }, [ Skill::BundledFile, :content ] => logo }.each do |(model, column), value|
      record = example(model)
      sealed = seal(model, column, value)
      assert ActiveRecord::Encryption.message_serializer.load(sealed).headers.compressed, "#{model}.#{column} is compressed"
      store(record, column, sealed)
      assert_equal value, record.reload[column], "#{model}.#{column}"
    end
  end

  test "exact lookups find deterministic values a sealing release wrote" do
    pairs = SAMPLES.flat_map { |model, samples| samples.filter_map { |column, value| [ model, column, value ] if encryption(model, column).deterministic? } }
    assert_equal 12, pairs.size
    pairs.each do |model, column, value|
      record = example(model)
      store(record, column, seal(model, column, value))
      assert sealed?(raw(record, column)), "#{model}.#{column} was sealed"
      assert_equal record, model.find_by(column => value), "#{model}.#{column} find_by"
      assert_equal [ record ], model.where(column => value).to_a, "#{model}.#{column} where"
    end
  end

  test "uniqueness refuses a duplicate of a sealed value and of a plaintext one" do
    sealed = example(Document)
    title = SAMPLES.fetch(Document).fetch(:title)
    store(sealed, :title, seal(Document, :title, title))
    plain = sealed.agent.documents.create!(title: "Plain canvas title")
    assert_plaintext "Plain canvas title", plain, :title
    [ title, "Plain canvas title" ].each do |taken|
      assert_equal taken, sealed.agent.documents.find_by(title: taken)&.title
      duplicate = sealed.agent.documents.new(title: taken)
      assert_not duplicate.valid?, taken
      assert_includes duplicate.errors[:title], "has already been taken"
    end

    note = sealed.agent.notes.create!(key: "sealed-key", body: "Sealed")
    store(note, :key, seal(Note, :key, "sealed-key"))
    duplicate = sealed.agent.notes.new(key: "sealed-key", body: "Again")
    assert_not duplicate.valid?
    assert_includes duplicate.errors[:key], "has already been taken"
  end

  test "search, previews and documents read sealed and plaintext notes, messages and titles" do
    agent = create_user.agents.sole
    conversation = create_conversation(agent)
    sealed = agent.memory_lines.remember("sealed-note", "Rare sealed words")
    store(sealed, :key, seal(MemoryLine, :key, "sealed-note"))
    store(sealed, :body, seal(MemoryLine, :body, "Rare sealed words"))
    plain = agent.memory_lines.remember("plain-note", "made-up")
    store(plain, :body, "Rare plain words") # as a row from before sealing
    assert_equal %w[ plain-note sealed-note ], call(conversation, "list_notes", query: "rare")[:notes].pluck(:key).sort
    assert_equal "Rare sealed words", call(conversation, "list_notes", query: "sealed-note")[:notes].first[:body]

    message = conversation.messages.create!(entry_id: 1, entry_key: "1", role: "user", content: "Rare sealed message")
    assert sealed?(raw(message, :content))
    assert_equal [ conversation.id ], Agent::MessageSearch.new(agent, "sealed MESSAGE").conversation_ids
    assert_equal "Rare sealed message", agent.conversations.with_preview.find(conversation.id).preview

    document = agent.documents.create!(title: "Sealed canvas").tap { it.revise("Sealed body", by: "agent") }
    store(document, :title, seal(Document, :title, "Sealed canvas"))
    store(document.versions.sole, :body, seal(Document::Version, :body, "Sealed body"))
    listed = call(conversation, "list_documents", title: "sealed")[:documents]
    assert_equal [ [ "Sealed canvas", "Sealed body".length ] ], listed.map { it.values_at(:title, :size) }
  end

  test "another person's user on a machine is refused when it was sealed too" do
    theirs = example(Computer)
    theirs.update_columns(provider: "ssh", ssh_host: "homeserver")
    store(theirs, :ssh_user, seal(Computer, :ssh_user, "private-login"))
    computer = create_user(name: "Bob").agents.sole.build_computer(provider: "ssh", state: "off", ssh_host: "homeserver", ssh_user: "private-login")

    assert_not computer.valid?
    assert_equal [ "is another person’s on homeserver: ask them, or use a user of your own" ], computer.errors[:ssh_user]
  end

  test "usage reports return the same totals and breakdowns over sealed content" do
    conversation = example(Conversation)
    agent = conversation.agent
    workspace = agent.workspace
    workspace.model_usages.create!(agent: agent, agent_name: agent.name, conversation: conversation, payer: workspace,
      model: "local/stand-in", input: 9, output: 3, cost: 0.25, total_tokens: 12, filed_under: "Test file")
    period = ModelUsage::Period.month(workspace.model_usages, Time.current)
    report = -> { [ period.total, period.by_agent, period.by_model, period.by_payer, period.by_file ] }
    before = report.call
    assert_equal 12, before.first.total_tokens

    store(conversation, :title, seal(Conversation, :title, "Sealed thread"))
    store(agent, :instructions, seal(Agent, :instructions, "Sealed instructions"))

    assert_equal before, report.call
  end

  test "protected content is always sealed and cannot read plaintext" do
    PROTECTED_CONTENT.each do |model, samples|
      record = example(model)
      samples.each do |column, value|
        assert sealed?(raw(record, column)), "#{model}.#{column} is sealed"
        assert_equal value, record.reload[column], column
        store(record, column, value.is_a?(String) ? value : value.to_json)
        assert_raises(ActiveRecord::Encryption::Errors::Decryption) { record.reload[column] }
      end
    end
  end

  private
    # Typed inserts, so storage is tested apart from each model's callbacks.
    def example(model)
      (@examples ||= {})[model] ||= begin
        attributes = required(model).merge(CREDENTIALS.fetch(model, {}), REPLY_GRANTS.fetch(model, {}),
          PROTECTED_CONTENT.fetch(model, {}), SAMPLES.fetch(model, {}), SEALED_CONTENT.fetch(model, {}))
        id = model.insert_all!([ attributes ]).first.fetch("id")
        model.find(id)
      end
    end

    def required(model)
      case model.name
      when "User" then { oidc_sub: "synthetic-user" }
      when "Workspace" then { name: "Synthetic workspace" }
      when "Agent" then { user_id: example(User).id, workspace_id: example(Workspace).id, name: "Test agent", email_name: "test-agent", model: "local/stand-in",
        instructions: "Test instructions" }
      when "Agent::VoiceCall" then { agent_id: example(Agent).id, body_digest: "synthetic-call-digest", delivery_id: "synthetic-delivery" }
      when "Agent::VoiceCall::Report" then { voice_call_id: example(Agent::VoiceCall).id, workspace_id: example(Workspace).id, actor_id: example(User).id }
      when "Conversation" then { agent_id: example(Agent).id, user_id: example(User).id, listed_at: Time.current, request_id: "test-thread" }
      when "Invocation" then { conversation_id: example(Conversation).id, task_id: "task", call_id: "call", tool_name: "test_tool", digest: "digest" }
      when "OutboundCall" then { invocation_id: example(Invocation).id, key: "synthetic-call-key" }
      when "Agent::CalendarServer" then { agent_id: example(Agent).id, vault_entry: "calendar" }
      when "Agent::GmailInbox" then { agent_id: example(Agent).id, mcp_server_id: example(McpServer).id, enabled_by_id: example(User).id }
      when "Agent::GmailInbox::Receipt" then { gmail_inbox_id: example(Agent::GmailInbox).id, gmail_message_id: "test-mail" }
      when "Agent::MailAccount" then { agent_id: example(Agent).id, vault_entry: "mail" }
      when "Computer" then { agent_id: example(Agent).id, name: "test-computer" }
      when "PaymentRequest" then { invocation_id: example(Invocation).id, amount: 10, currency: "USD" }
      when "Push::Device", "Push::Subscription" then { user_id: example(User).id }
      when "TelegramMessage" then { telegram_bot_id: example(TelegramBot).id, chat_id: -123, message_id: 1, sent_at: Time.current }
      when "Workspace::MailDomain" then { workspace_id: example(Workspace).id, domain: "example.test", smtp_host: "mail.example.test", vault_entry: "mail" }
      when "Answer" then { invocation_id: example(Invocation).id, decided_by_id: example(User).id }
      when "Dispatch" then { invocation_id: example(Invocation).id, key: "test-dispatch", tool_name: "test_tool", fingerprint: "fingerprint" }
      when "Helper" then { conversation_id: example(Conversation).id, call_id: "helper" }
      when "Message" then { conversation_id: example(Conversation).id, entry_id: 1, entry_key: "1", role: "user" }
      when "Share" then { user_id: example(User).id }
      when "Workspace::ApprovalChange" then { workspace_id: example(Workspace).id, changed_by_id: example(User).id, field: "approval_policy", new_value: "others" }
      when "Workspace::Import" then { workspace_id: example(Workspace).id, source_digest: "digest", source_version: "20261120020000" }
      when "Agent::Revision" then { agent_id: example(Agent).id, model: "local/stand-in" }
      when "Document", "Note" then { agent_id: example(Agent).id }
      when "MemoryLine" then { agent_id: example(Agent).id, kind: "note" }
      when "Document::Version" then { document_id: example(Document).id, number: 1, author: "person" }
      when "Prompt", "Skill" then { agent_id: example(Agent).id, name: "test-command" }
      when "Routine" then { agent_id: example(Agent).id, schedule: "0 * * * *" }
      when "SavedSignInGrant" then { workspace_id: example(Workspace).id, agent_id: example(Agent).id, grantor_id: example(User).id,
        vault_scope: "synthetic-route", vault_item_id: "00000000-0000-4000-8000-000000000001", saved_site_origin: "https://example.test" }
      when "SignInLink" then { invocation_id: example(Invocation).id, conversation_id: example(Conversation).id, entry_id: "test-entry", token_digest: "digest", expires_at: 1.day.from_now }
      when "Skill::BundledFile" then { skill_id: example(Skill).id, path: "script", size: 8 }
      when "Workflow" then { conversation_id: example(Conversation).id, kind: "parallel" }
      when "Workflow::Run" then { workflow_id: example(Workflow).id, call_id: "run" }
      when "Workflow::Step" then { run_id: example(Workflow::Run).id, position: 1, call_id: "step" }
      when "Workspace::Membership" then { workspace_id: example(Workspace).id, user_id: example(User).id }
      when "Workspace::Proposal" then { workspace_id: example(Workspace).id, proposed_by_id: example(User).id }
      when "Workspace::Revision" then { workspace_id: example(Workspace).id }
      when "CampfireBot" then { agent_id: example(Agent).id, token: "made-up-webhook-token" }
      when "ConcourseAgent" then { agent_id: example(Agent).id, organization: "test", handle: "test-agent", client_id: "test-id" }
      when "Credential" then { owner_type: "User", owner_id: example(User).id, kind: "openai_key", name: "Synthetic key" }
      when "Conversation::Submission" then { conversation_id: example(Conversation).id, request_id: "test-submit", input_digest: "input", payload_digest: "payload", definition_digest: "def" }
      when "GmailReplyGrant" then { mcp_server_id: example(McpServer).id, agent_id: example(Agent).id }
      when "GoogleAccountStart" then { mcp_server_id: example(McpServer).id, issued_by_id: example(User).id, expected_email_digest: "digest",
        target_digest: "digest", token_digest: "digest", expires_at: 1.hour.from_now }
      when "McpServer" then { workspace_id: example(Workspace).id, user_id: example(User).id, name: "test-mcp" }
      when "TelegramBot" then { agent_id: example(Agent).id, vault_entry: "telegram" }
      when "Workspace::InstallConnector" then { workspace_id: example(Workspace).id, name: "wiki" }
      when "ApprovalPhone" then { user_id: example(User).id, agent_id: example(Agent).id, number: "6045550199" }
      when "ApprovalText" then { invocation_id: example(Invocation).id, user_id: example(User).id, agent_id: example(Agent).id, code: "1234", version: "synthetic-version", expires_at: 1.hour.from_now }
      when "PhoneNumberOrder" then { agent_id: example(Agent).id }
      when "Voicemail" then { agent_id: example(Agent).id, recording_sid: "rec-synthetic-1" }
      else raise "No synthetic row for #{model}"
      end
    end

    # The attribute's encryption, beneath any normalizing.
    def encryption(model, column)
      type = model.type_for_attribute(column.to_s)
      type = type.cast_type until type.is_a?(ActiveRecord::Encryption::EncryptedAttributeType)
      type
    end

    # As a release that seals content writes it: this scheme, a plain encryptor.
    def seal(model, column, value)
      type = encryption(model, column)
      ActiveRecord::Encryption::Encryptor.new.encrypt(type.cast_type.serialize(value).to_s,
        key_provider: type.key_provider, cipher_options: { deterministic: type.deterministic? })
    end

    def call(conversation, name, **arguments)
      conversation.tool(name).new(Invocation.new(conversation: conversation, tool_name: name, arguments: arguments)).call(**arguments)
    end

    def sealed?(stored) = ActiveRecord::Encryption::Encryptor.new.encrypted?(stored)

    def assert_plaintext(value, record, column)
      stored = raw(record, column)
      assert_not sealed?(stored), "#{record.class}.#{column} is stored sealed"
      assert_equal value, encryption(record.class, column).cast_type.deserialize(stored), "#{record.class}.#{column} as stored"
    end

    def raw(record, column)
      record.class.with_connection do |db|
        db.select_value("SELECT #{db.quote_column_name(column)} FROM #{db.quote_table_name(record.class.table_name)} WHERE id = #{db.quote(record.id)}")
      end
    end

    def store(record, column, value)
      value = ActiveModel::Type::Binary::Data.new(value) if record.class.columns_hash.fetch(column.to_s).type == :binary
      record.class.with_connection do |db|
        db.execute("UPDATE #{db.quote_table_name(record.class.table_name)} SET #{db.quote_column_name(column)} = #{db.quote(value)} WHERE id = #{db.quote(record.id)}")
      end
    end
end
