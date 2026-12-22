require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An agent's memory is one log, its own: each
# save and each forget is a line added, never one changed or removed, and
# the last line for a key is what it holds.
class MemoryLineTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @agent = create_user.agents.sole
    @memory = @agent.memory_lines
  end

  test "saving and forgetting only add lines; the last line for a key is what it holds" do
    @memory.remember("seats", "Aisle")
    @memory.remember("seats", "Window")
    @memory.remember("gate", "4512")
    @memory.forget("gate")

    assert_equal %w[ note note note forget ], @memory.order(:id).pluck(:kind)
    assert_equal [ [ "seats", "Window" ] ], @memory.current.pluck(:key, :body)
    assert_nil @memory.current.find_by(key: "gate")
    @memory.remember("gate", "7781")
    assert_equal [ "gate", "seats" ], @memory.current.order(:key).pluck(:key)
  end

  test "what it holds is one query: the last line for each key, a forgotten key not at all" do
    @memory.remember("seats", "Aisle")
    @memory.remember("seats", "Window")
    @memory.remember("gate", "4512")
    @memory.forget("gate")

    assert_queries_count(1) { assert_equal [ [ "seats", "Window" ] ], @memory.current.pluck(:key, :body) }
  end

  test "forgetting a key leaves its words nowhere: earlier lines blank, its old note row gone, all at once" do
    other = create_user(name: "Robin").agents.sole
    @agent.notes.create!(key: "gate", body: "4512 at the side door")
    other.notes.create!(key: "gate", body: "Robin's own")
    @memory.remember("gate", "4512 at the side door")
    @memory.remember("gate", "4512, side door")
    @memory.remember("seats", "Window")

    @memory.forget("gate")

    assert_equal [ [ "note", nil ], [ "note", nil ], [ "forget", nil ] ], @memory.where(key: "gate").order(:id).pluck(:kind, :body)
    assert_nil @agent.notes.find_by(key: "gate")
    assert_equal [ "Window" ], @memory.where(key: "seats").pluck(:body)
    assert_equal [ "Robin's own" ], other.notes.pluck(:body), "another agent's note is its own"
    assert_not_includes MemoryLine.connection.select_values("SELECT body FROM memory_lines").compact.map { MemoryLine.type_for_attribute(:body).deserialize(it) }.join, "side door"
  end

  test "a forget that fails changes nothing" do
    @agent.notes.new(key: "../gate", body: "4512").save!(validate: false) # a key from before the key rule
    @memory.new(kind: "note", key: "../gate", body: "4512").save!(validate: false)

    assert_raises(ActiveRecord::RecordInvalid) { @memory.forget("../gate") }

    assert_equal [ "4512" ], @memory.pluck(:body)
    assert_equal "4512", @agent.notes.find_by!(key: "../gate").body
  end

  test "destroying an agent removes its legacy notes rows without tripping the foreign key" do
    @agent.notes.create!(key: "gate", body: "4512")
    @agent.memory_lines.remember("gate", "4512")

    assert_difference -> { @agent.notes.count }, -1 do
      @agent.destroy!
    end
  end

  test "a line is never changed or removed once written" do
    line = @memory.remember("seats", "Window")

    assert_raises(ActiveRecord::ReadOnlyRecord) { line.update!(body: "Aisle") }
    assert_raises(ActiveRecord::ReadOnlyRecord) { line.destroy! }
    assert_equal [ "Window" ], @memory.pluck(:body)
  end

  test "one agent's lines are its own" do
    other = create_user(name: "Robin").agents.sole
    other.memory_lines.remember("seats", "Aisle")
    @memory.remember("seats", "Window")

    assert_equal [ "Window" ], @memory.current.pluck(:body)
    assert_equal [ "Aisle" ], other.memory_lines.current.pluck(:body)
  end

  test "a body is sealed where it is kept" do
    @memory.remember("gate-code", "4512 at the side door")

    assert_not_includes MemoryLine.connection.select_values("SELECT body FROM memory_lines").join, "side door"
    assert_equal "4512 at the side door", @memory.sole.body
  end

  test "a saved line keeps a note's rules; a forget line holds no body" do
    assert_raises(ActiveRecord::RecordInvalid) { @memory.remember("has spaces", "x") }
    assert_raises(ActiveRecord::RecordInvalid) { @memory.remember("k" * 65, "x") }
    assert_raises(ActiveRecord::RecordInvalid) { @memory.remember("seats", "") }
    assert_raises(ActiveRecord::RecordInvalid) { @memory.remember("seats", "x" * 16_385) }
    assert_raises(ActiveRecord::RecordInvalid) { @memory.create!(kind: "forget", key: "seats", body: "x") }
    assert_raises(ActiveRecord::RecordInvalid) { @memory.create!(kind: "rewrite", key: "seats") }
    assert_equal 0, @memory.count
  end

  # A sealing release writes a key sealed, and a release that doesn't reads it
  # back (EncryptsContent), so one key can be stored both ways.
  test "a key stored sealed is still one key: saved again it holds one value, forgotten it holds none" do
    seal_key @memory.remember("seats", "Window")
    @memory.remember("seats", "Aisle")
    assert_equal [ [ "seats", "Aisle" ] ], @memory.current.pluck(:key, :body)

    seal_key @memory.remember("gate", "4512")
    @memory.forget("gate")
    assert_equal [ "seats" ], @memory.current.pluck(:key)
  end

  private
    def seal_key(line)
      type = MemoryLine.type_for_attribute(:key)
      type = type.cast_type until type.is_a?(ActiveRecord::Encryption::EncryptedAttributeType)
      sealed = ActiveRecord::Encryption::Encryptor.new.encrypt(line.key, key_provider: type.key_provider, cipher_options: { deterministic: true })
      MemoryLine.where(id: line.id).update_all([ "key = ?", sealed ])
      assert_equal sealed, MemoryLine.lease_connection.select_value("SELECT key FROM memory_lines WHERE id = #{line.id}")
      assert_equal line.key, line.reload.key
    end
end
