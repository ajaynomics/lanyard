require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::ExportableTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user(name: "Alice", email: "alice@example.test")
    @member = create_user(name: "Bob", email: "bob@example.test")
    @workspace = Workspace.make(name: "Field Office", owner: @owner)
    @workspace.memberships.create!(user: @member, role: "member")
    @agent = @owner.start_agent("Scout", workspace: @workspace)
    @agent.memory_lines.remember("travel", "Safe note.")
  end

  test "export_ready? and find_export! enforce attachment, freshness, owner, and latest blob" do
    assert_not @workspace.export_ready?
    assert_raises(ActiveRecord::RecordNotFound) { Workspace.find_export!("bad-token", by: @owner) }

    @workspace.export!
    @workspace.reload
    assert_predicate @workspace, :export_ready?
    assert_equal "field-office-export.zip", @workspace.export.filename.to_s
    assert_equal "application/zip", @workspace.export.content_type

    entries = {}
    Zip::InputStream.open(StringIO.new(@workspace.export.download)) do |zip|
      while (entry = zip.get_next_entry)
        entries[entry.name] = zip.read
      end
    end
    assert_includes entries.keys, "scout-#{@agent.id}/instructions.md"
    assert_equal "Safe note.", entries.fetch("scout-#{@agent.id}/notes/travel.md")

    token = @workspace.generate_token_for(:export)
    assert_equal @workspace, Workspace.find_export!(token, by: @owner)
    assert_raises(ActiveRecord::RecordNotFound) { Workspace.find_export!(token, by: @member) }

    travel(Workspace::Exportable::EXPORT_LASTS + 1.minute) do
      assert_not @workspace.export_ready?
      assert_raises(ActiveRecord::RecordNotFound) { Workspace.find_export!(token, by: @owner) }
    end

    @workspace.export!
    assert_raises(ActiveRecord::RecordNotFound) { Workspace.find_export!(token, by: @owner) }
    assert_equal @workspace, Workspace.find_export!(@workspace.reload.generate_token_for(:export), by: @owner)
  end

  # The year page says her export holds her contacts: the outside people the owner routed to an
  # assistant (Workspace::ContactRoute), one row each, at the zip's root.
  test "the export holds each routed contact, by its fields, and no other workspace's" do
    @workspace.contact_routes.create!(contact: "Pat@Example.test", agent: @agent)
    @workspace.contact_routes.create!(contact: "(416) 555-0199", agent: @agent)
    other = Workspace.make(name: "Elsewhere", owner: @member)
    other.contact_routes.create!(contact: "robin@example.test", agent: @member.start_agent("Desk", workspace: other))

    routed = @workspace.contact_routes.to_h { [ it.contact, it.created_at.utc.iso8601 ] }
    assert_equal <<~CSV, export_entries.fetch("contacts.csv")
      contact,assistant,folder,routed_at
      "(416) 555-0199","Scout","scout-#{@agent.id}","#{routed.fetch("4165550199")}"
      "pat@example.test","Scout","scout-#{@agent.id}","#{routed.fetch("pat@example.test")}"
    CSV
  end

  test "a name with a comma or a quote stays one field" do
    @agent.update!(name: %(Scout, "the" Second))
    @workspace.contact_routes.create!(contact: "pat@example.test", agent: @agent)
    line = export_entries.fetch("contacts.csv").lines.second
    assert line.start_with?(%("pat@example.test","Scout, ""the"" Second","scout-the-second-#{@agent.id}",)), line
  end

  test "with no routed contact, contacts.csv is there with its header alone" do
    assert_equal "contact,assistant,folder,routed_at\n", export_entries.fetch("contacts.csv")
  end

  private
    def export_entries
      @workspace.export!
      entries = {}
      Zip::InputStream.open(StringIO.new(@workspace.reload.export.download)) do |zip|
        while (entry = zip.get_next_entry)
          entries[entry.name] = zip.read.force_encoding(Encoding::UTF_8)
        end
      end
      entries
    end
end
