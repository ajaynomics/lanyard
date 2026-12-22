# Until the consent box, a person asked for texts by confirming the code we
# texted to her cell. Each cell confirmed before it agreed when it was
# confirmed; a cell never confirmed has not agreed, and neither has one that
# texted STOP to any agent (Agent#texts_stopped?): a STOP takes the agreement back.
# Cells are sealed as ApprovalPhone seals them (EncryptsContent, with the install's
# deterministic key), so each is read here in Ruby and matched on its number;
# no SQL compares a sealed value.
class BackfillApprovalPhonesTextsAgreedAt < ActiveRecord::Migration[8.2]
  def up
    stopped = select_values("SELECT texts_stopped FROM agents").flat_map { it.is_a?(String) ? JSON.parse(it) : it }.to_set
    number = Class.new(ActiveRecord::Base) { # not an ApplicationRecord: no model of the app's (tenancy_scoping_test)
      include EncryptsContent
      self.table_name = "approval_phones"
      def self.name = "BackfillApprovalPhonesTextsAgreedAt::Phone"
      encrypts_content :number, deterministic: true # as ApprovalPhone seals it
    }.type_for_attribute(:number)
    agreed = select_rows("SELECT id, number FROM approval_phones").filter_map { |id, sealed| id unless stopped.include?(number.deserialize(sealed)) }
    set = agreed.each_slice(500).sum { update("UPDATE approval_phones SET texts_agreed_at = confirmed_at WHERE id IN (#{it.join(", ")})") }
    say "recorded #{set} confirmed cells as agreeing to texts; #{stopped.size} numbers texted STOP"
  end

  def down
  end
end
