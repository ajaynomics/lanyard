class IndexInvocationsByCallRoot < ActiveRecord::Migration[8.2]
  def change
    root = if connection.adapter_name == "PostgreSQL"
      "split_part(call_id, '/', 1)"
    else
      "substr(call_id, 1, instr(call_id || '/', '/') - 1)"
    end
    add_index :invocations, "conversation_id, #{root}",
      name: "index_invocations_on_conversation_id_and_call_root"
  end
end
