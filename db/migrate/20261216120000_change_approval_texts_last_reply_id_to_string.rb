# A reply's id is voip.ms's number or Telnyx's "telnyx:<uuid>" (ApprovalText#answer).
# Numbers already kept stay, as their digits.
class ChangeApprovalTextsLastReplyIdToString < ActiveRecord::Migration[8.2]
  def up
    change_column :approval_texts, :last_reply_id, :string
  end

  # Only a number goes back into the bigint; a Telnyx id is let go, so its
  # reply could be read once more.
  def down
    select_rows("SELECT id, last_reply_id FROM approval_texts WHERE last_reply_id IS NOT NULL").each do |id, reply|
      execute "UPDATE approval_texts SET last_reply_id = NULL WHERE id = #{Integer(id)}" unless reply.to_s.match?(/\A\d+\z/)
    end
    change_column :approval_texts, :last_reply_id, :bigint
  end
end
