# One table of the copy and how its rows come here (docs/import.md): which
# columns name another record that came, and so take that record's id here;
# what is set afresh; what is dropped, and why; and which rows stay behind.
# Every other column the two releases share is written as stored there,
# except an encrypted one, read with the other install's keys and written
# again under this install's.
class Workspace::Import::Table
  AGENT = { "agent_id" => "agents" }.freeze
  CONVERSATION = { "conversation_id" => "conversations" }.freeze
  INVOCATION = { "invocation_id" => "invocations" }.freeze
  # SQLite stores booleans as integers. A different value is not a choice we can carry.
  BOOLEANS = { 0 => false, 1 => true, false => false, true => true, nil => nil }.freeze
  # Kept beside a row's words (Message.content_metadata, Document::Version),
  # so made afresh from them: a copy from before has none.
  METADATA = { "messages" => %w[ list_preview concourse_mail ], "document_versions" => %w[ body_characters ] }.freeze

  # In order: each after the tables it names, but for a reference filled in once all have come.
  def self.all
    @all ||= [
      new("agents", Agent, references: { "user_id" => "users", "mail_to_agent_id" => "agents", "parent_id" => "agents" }, set: { "workspace_id" => ->(_, run) { run.workspace.id } }),
      new("agent_revisions", Agent::Revision, references: AGENT,
        drop: %w[ invocation_id approval_id instruction_workspace_id restored_by_id restored_from_id ].index_with { "instruction provenance was scoped to the other install" }),
      new("memory_lines", MemoryLine, references: AGENT, only: MemoryLine::CURRENT, passed: "a later line holds its key"),
      # Copies from before 20261215 hold notes without memory_lines: map them
      # into memory_lines rather than writing to the legacy notes table.
      new("notes", MemoryLine, references: AGENT, set: { "kind" => "note" },
        superseded_by: "memory_lines", passed: "carried in memory_lines"),
      new("prompts", Prompt, references: AGENT),
      new("skills", Skill, references: AGENT),
      new("skill_bundled_files", Skill::BundledFile, references: { "skill_id" => "skills" }),
      new("documents", Document, references: AGENT.merge("seen_version_id" => "document_versions")),
      new("document_versions", Document::Version, references: { "document_id" => "documents" }),
      new("routines", Routine, references: AGENT),
      new("permissions", Permission, references: AGENT.merge("granted_by_id" => "users")),
      # A Sprite's name is the other install's, under a prefix this install's
      # Sprites token is refused (#167): it takes this install's name for its
      # agent. Its old Sprites are named where its files are (Threads.host_steps).
      # Its Sprites here are new, so made from this install's image, nothing is
      # told yet, and a mark to keep the old Sprite as it was stays behind with it.
      new("computers", Computer, references: AGENT,
        set: { "name" => ->(row, run) { row["provider"] == "sprites" ? Computer.named_after(run.id("agents", row["agent_id"])) : row["name"] },
               "image" => ->(row, _) { Computer.image_for(row["provider"]) }, "image_told_at" => nil, "keep_image" => false },
        drop: { "ssh_keyring" => "an SSH key held by the other install's sidecar; the agent's own key here is used instead" }),
      new("concourse_agents", ConcourseAgent, references: AGENT.merge("bridge_approved_by_id" => "users")),
      new("campfire_bots", CampfireBot, references: AGENT),
      new("telegram_bots", TelegramBot, references: AGENT),
      new("telegram_messages", TelegramMessage, references: { "telegram_bot_id" => "telegram_bots" }),
      new("agent_mail_accounts", Agent::MailAccount, references: AGENT),
      new("agent_mail_account_folders", Agent::MailAccount::Folder, references: { "mail_account_id" => "agent_mail_accounts" }),
      new("agent_calendar_servers", Agent::CalendarServer, references: AGENT),
      # The other sidecar's thread is carried after (Workspace::Import::Threads), under an id of this sidecar's.
      new("conversations", Conversation, references: { "user_id" => "users", "agent_id" => "agents", "parent_id" => "conversations", "root_id" => "conversations" },
        set: { "forked_at_entry_id" => ->(row, run) { run.entries.id(row["forked_at_entry_id"]) } },
        drop: { "durable_id" => "the other sidecar's id for the thread; it is carried into this sidecar under one of its own (Threads below)",
                "last_entry_id" => "how far the other sidecar's thread was read; the carried thread is read from where it was carried",
                "sprite_image" => "the image of the other install's Sprite; the thread's Sprite here says its own when it is made" }),
      # Only the owner's own, switched on, with their settings and which
      # agents use them: a connector holds the credentials of whoever set it
      # up, and in a shared workspace every member reaches it. Nothing it
      # signed in with or was given comes (Reconnect): the owner reconnects it here.
      new("mcp_servers", McpServer, references: { "user_id" => "users", "conversation_id" => "conversations" },
        set: { "workspace_id" => ->(_, run) { run.workspace.id },
               "sign_in_needed" => ->(row, _) { Workspace::Import::Reconnect.signs_in?(row) },
               "refresh_error" => ->(row, _) { Workspace::Import::Reconnect.problem(row) } },
        drop: Workspace::Import::Reconnect::SIGN_IN.index_with { "a sign-in through the other install's OAuth client; the owner signs in again here" }
          .merge(Workspace::Import::Reconnect::KEYS.index_with { "a key the owner gave the other install; they give it again here" }),
        leave: ->(row, owner) do
          if row["install"] then "the other install's own connector to its wiki or CRM: a workspace here turns on this install's own"
          elsif row["user_id"] != owner then "another person's: the owner imports only their own"
          elsif row["enabled"].to_i.zero? then "switched off there"
          end
        end),
      new("core_connectors", Agent::CoreConnector, references: AGENT.merge("mcp_server_id" => "mcp_servers")),
      new("connector_moves", Agent::ConnectorMove, references: AGENT.merge("mcp_server_id" => "mcp_servers")),
      new("messages", Message, references: CONVERSATION.merge("author_id" => "users"),
        set: { "entry_id" => ->(row, run) { run.entries.id(row["entry_id"]) }, "entry_key" => ->(row, run) { run.entries.key(row["entry_key"]) } }),
      new("invocations", Invocation, references: CONVERSATION),
      new("answers", Answer, references: INVOCATION.merge("decided_by_id" => "users")),
      new("approvals", Approval, references: INVOCATION.merge("decided_by_id" => "users")),
      new("payment_requests", PaymentRequest, references: INVOCATION),
      new("uploads", Upload, references: CONVERSATION),
      new("helpers", Helper, references: CONVERSATION),
      # Tasks from before progress notes were passed on, as 20261116080000 marks them.
      new("peer_tasks", PeerTask, references: CONVERSATION.merge("concourse_agent_id" => "concourse_agents"), before: { "notes_followed" => false }),
      new("workflows", Workflow, references: CONVERSATION),
      new("workflow_runs", Workflow::Run, references: { "workflow_id" => "workflows" }),
      new("workflow_steps", Workflow::Step, references: { "run_id" => "workflow_runs" })
    ]
  end

  def self.named(name) = all.find { it.name == name }

  def self.for_record_type(record_type) = all.find { it.model.name == record_type }

  # What the copy holds that is not written here, said plainly.
  def self.not_carried(source)
    [ Workspace::Import::People::TABLE, *all ].select { source.table?(it.name) }.flat_map { it.not_carried(source) }
  end

  attr_reader :name, :model, :references

  # only: the rows that come, as SQL; the rest stay, said as passed.
  # superseded_by: another source table that already carries these rows; when
  # the copy has it, every row of this table stays behind with `passed`.
  def initialize(name, model, references: {}, set: {}, drop: {}, before: {}, leave: nil, only: nil, superseded_by: nil, passed: nil)
    @name, @model, @references, @set, @drop, @before, @leave, @only, @superseded_by, @passed =
      name, model, references, set, drop, before, leave, only, superseded_by, passed
  end

  def copy(run)
    run.ids(name)
    if @superseded_by && run.source.table?(@superseded_by)
      count = run.source.count(name)
      run.leave(name, @passed, count) if count.positive?
      return
    end
    coming = run.source.ids(name, @only) if @only
    run.source.each(name) { coming.nil? || coming.include?(it["id"]) ? copy_row(it, run) : run.leave(name, @passed) }
  end

  # Whether a row comes for the owner (the copy's id of them), rather than staying in the copy.
  def comes?(row, owner) = !@leave&.(row, owner)

  def copy_row(row, run)
    reason = @leave&.(row, run.owner)
    return run.leave(name, reason) if reason
    values = values(row, run)
    return run.leave(name, "needs a record that stays in the copy") if values.value?(:missing)
    deferred = values.select { |_, value| value == :deferred }.keys
    id = insert(values.merge(deferred.index_with { nil }))
    run.ids(name)[row["id"]] = id
    deferred.each { run.defer(name, id, it, to: references.fetch(it), source_id: row[it]) }
  end

  # The row as written here, an encrypted column as its plaintext: a
  # reference as the id here of the record it names, or, until that record
  # has come, :deferred; :missing if that record stays behind.
  def values(row, run, final: false)
    values = (columns(run.source) - METADATA.fetch(name, [])).index_with do |column|
      if @set.key?(column) then @set[column].respond_to?(:call) ? @set[column].(row, run) : @set[column]
      elsif @drop.key?(column) then nil
      elsif !row.key?(column) then @before.fetch(column)
      elsif references.key?(column) then reference(column, row, run, final:)
      elsif encrypted?(column) then read_source(column, row[column], run.keys)
      else row[column]
      end
    end
    values.merge(metadata(values))
  end

  # The columns written: those both releases have, those set afresh, and
  # those the copy predates that take a value of their own.
  def columns(source)
    (source.columns(name) | @set.keys | @drop.keys | @before.keys | METADATA.fetch(name, [])) & (model.column_names - %w[ id ])
  end

  def encrypted?(column) = model.encrypted_attributes.to_a.include?(column.to_sym)

  # Those read and written again: a dropped one is never read.
  def encrypted_columns(source) = (source.columns(name) & model.column_names - @drop.keys).select { encrypted?(it) }

  # A value as the copy holds it, an encrypted one read with the other
  # install's keys by its column's own scheme: plaintext where the column
  # still reads plaintext, as a value from before it was encrypted.
  def read_source(column, value, keys)
    return value if value.nil? || !encrypted?(column)
    type = encryption(column)
    type.cast_type.serialize(type.cast_type.deserialize(keys.decrypt(value, allow_plain: type.support_unencrypted_data?)))
  end

  # The plaintext of an encrypted column as written here, under this install's keys.
  def plaintext(column, ciphertext)
    type = encryption(column)
    ciphertext && type.cast_type.serialize(type.deserialize(ciphertext))
  end

  def not_carried(source)
    dropped = @drop.select { |column, _| source.columns(name).include?(column) }.map { |column, reason| "#{name}.#{column}: #{reason}" }
    unknown = (source.columns(name) - model.column_names).map { "#{name}.#{it}: no such column at this release" }
    dropped + unknown
  end

  private
    def metadata(values)
      case name
      when "messages"
        Message.content_metadata(values["role"], values["content"], Message.type_for_attribute("tool_calls").deserialize(values["tool_calls"])).stringify_keys
      when "document_versions" then { "body_characters" => values.fetch("body").length }
      else {}
      end
    end

    def reference(column, row, run, final:)
      source_id = row[column]
      return if source_id.nil?
      # An older release can leave a manager who moved to another workspace.
      if name == "agents" && column == "parent_id"
        parent = run.source.find("agents", source_id)
        return unless parent && parent["workspace_id"] == row["workspace_id"]
      end
      if (id = run.id(references[column], source_id)) then id
      elsif !final && (references[column] == name || !run.came?(references[column])) then :deferred
      elsif model.columns_hash.fetch(column).null then nil
      else :missing
      end
    end

    def insert(values)
      connection = model.connection
      quoted = values.map { |column, value| connection.quote(value_for_sql(column, value)) }
      connection.insert("INSERT INTO #{connection.quote_table_name(model.table_name)} (#{values.keys.map { connection.quote_column_name(it) }.join(", ")}) VALUES (#{quoted.join(", ")})")
    end

    def value_for_sql(column, value)
      value = encrypt(column, value) if encrypted?(column)
      case model.columns_hash.fetch(column).type
      when :binary then value && ActiveModel::Type::Binary::Data.new(value)
      when :boolean
        BOOLEANS.fetch(value) { raise Workspace::Import::Refused, "#{name}.#{column} has an invalid SQLite boolean" }
      else value
      end
    end

    def encrypt(column, plaintext)
      type = encryption(column)
      plaintext && type.serialize(type.cast_type.deserialize(plaintext))
    end

    # The column's encryption, beneath any normalizing: what is carried is
    # what was stored, not what a person would type today. Content is
    # encrypted outside its normalizing (EncryptsContent).
    def encryption(column)
      type = model.type_for_attribute(column)
      type = type.cast_type until type.is_a?(ActiveRecord::Encryption::EncryptedAttributeType)
      stored = type.cast_type
      stored = stored.cast_type while stored.is_a?(ActiveModel::Attributes::Normalization::NormalizedValueType)
      stored.equal?(type.cast_type) ? type : ActiveRecord::Encryption::EncryptedAttributeType.new(scheme: type.scheme, cast_type: stored)
    end
end
