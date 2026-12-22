require "test_helper"
require "sqlite3"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::ImportUnitsTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "Reconnect.signs_in? distinguishes OAuth sign-in connectors from keyed and plain ones" do
    assert Workspace::Import::Reconnect.signs_in?({ "sign_in_needed" => 1 })
    assert Workspace::Import::Reconnect.signs_in?({ "oauth_tokens" => "enc" })
    assert Workspace::Import::Reconnect.signs_in?({ "oauth_app" => "google" })
    assert Workspace::Import::Reconnect.signs_in?({ "oauth_scope" => "gmail" })

    assert_not Workspace::Import::Reconnect.signs_in?({})
    assert_not Workspace::Import::Reconnect.signs_in?({ "sign_in_needed" => 0 })
    assert_not Workspace::Import::Reconnect.signs_in?({ "token" => "enc", "oauth_app" => "google", "sign_in_needed" => 1 })
    assert_equal Workspace::Import::Reconnect::ADD_AGAIN, Workspace::Import::Reconnect.how({ "headers" => "enc", "oauth_app" => "google" })
    assert_equal Workspace::Import::Reconnect::SIGN_IN_AGAIN, Workspace::Import::Reconnect.how({ "oauth_client" => "enc" })
    assert_nil Workspace::Import::Reconnect.how({})
  end

  test "Source#unfinished? detects non-empty WAL files and #computer_folder validates durable_id" do
    Dir.mktmpdir do |dir|
      source = Workspace::Import::Source.new(dir)
      wal = Pathname("#{source.database}-wal")

      assert_not source.unfinished?
      wal.write("")
      assert_not source.unfinished?, "0-byte WAL is not unfinished"
      wal.write("wal-bytes")
      assert_predicate source, :unfinished?

      direct = Pathname(dir).join("agent/computers/bot-7/42")
      FileUtils.mkdir_p(direct)
      assert_equal direct, source.computer_folder(7, "42")

      under_storage = Pathname(dir).join("storage/agent/computers/bot-8/99")
      FileUtils.mkdir_p(under_storage)
      assert_equal under_storage, source.computer_folder(8, 99)

      assert_nil source.computer_folder(7, "../42")
      assert_nil source.computer_folder(7, "abc")
      assert_nil source.computer_folder(7, nil)
      assert_nil source.computer_folder(7, "404")
    end
  end

  test "Table.for_record_type, encrypted_columns, not_carried, and read_source inspect source schemas and values" do
    assert_equal "agents", Workspace::Import::Table.for_record_type("Agent")&.name
    assert_nil Workspace::Import::Table.for_record_type("UnknownModel")

    Dir.mktmpdir do |dir|
      db = SQLite3::Database.new(File.join(dir, Workspace::Import::Source::DATABASE))
      db.execute("CREATE TABLE notes (id INTEGER PRIMARY KEY, agent_id INTEGER, key TEXT, body TEXT, extra_col TEXT)")
      db.execute("CREATE TABLE mcp_servers (id INTEGER PRIMARY KEY, name TEXT, token TEXT, oauth_tokens TEXT)")
      db.close

      source = Workspace::Import::Source.new(dir)
      notes = Workspace::Import::Table.named("notes")
      mcp = Workspace::Import::Table.named("mcp_servers")

      assert_equal %w[ key body ], notes.encrypted_columns(source)
      assert_not_includes notes.encrypted_columns(source), "agent_id"
      assert_empty mcp.encrypted_columns(source), "dropped encrypted columns are excluded"

      carried = Workspace::Import::Table.not_carried(source)
      assert_includes carried, "notes.extra_col: no such column at this release"
      assert carried.any? { it.start_with?("mcp_servers.token:") }
      assert carried.any? { it.start_with?("mcp_servers.oauth_tokens:") }

      assert_nil notes.read_source("body", nil, nil)
      assert_equal 7, notes.read_source("agent_id", 7, nil)

      keys = Struct.new(:seen) do
        def decrypt(value, allow_plain:)
          self.seen = [ value, allow_plain ]
          "decrypted-#{value}"
        end
      end.new
      assert_equal "decrypted-cipher", notes.read_source("body", "cipher", keys)
      assert_equal "cipher", keys.seen.first
    ensure
      source&.close
    end
  end

  test "Threads.differing flags missing or modified carried computer files and passes matching ones" do
    owner = create_user(name: "Alice", email: "alice@example.test")
    workspace = Workspace.make(name: "Field", owner: owner)
    agent = owner.start_agent("Scout", workspace: workspace)
    conversation = create_conversation(agent)
    conversation.update!(durable_id: "42")

    Dir.mktmpdir do |dir|
      previous = Rails.configuration.x.agent_computers
      Rails.configuration.x.agent_computers = Pathname(dir)
      workdir = Pathname(agent.workdir).join("42")
      FileUtils.mkdir_p(workdir)
      kept = workdir.join("notes.txt")
      kept.write("hello")
      digest = Digest::SHA256.file(kept).hexdigest

      import = Workspace::Import.new(workspace: workspace, report: {
        "computer_files" => {
          conversation.id.to_s => [ [ "notes.txt", digest, 5 ], [ "missing.txt", "0" * 64, 1 ] ]
        }
      })

      assert_equal [ "#{conversation.id}: missing.txt" ], Workspace::Import::Threads.differing(import)

      kept.write("tampered")
      assert_equal [ "#{conversation.id}: notes.txt", "#{conversation.id}: missing.txt" ],
        Workspace::Import::Threads.differing(import)
    ensure
      Rails.configuration.x.agent_computers = previous
    end
  end
end
