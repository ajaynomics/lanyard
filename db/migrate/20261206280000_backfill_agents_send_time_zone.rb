# Sign-up now saves the owner's zone as their agents' sending zone
# (User#take_time_zone), which Channels shows. Self-serve agents made before
# have none: they take the owner's browser zone, else their confirmed cell's
# (PhoneNumberOrder::Place.time_zone), as sign-up does. A zone already set
# stays; with neither, none. The cell is read through ApprovalPhone's own
# type, plain or sealed.
class BackfillAgentsSendTimeZone < ActiveRecord::Migration[8.2]
  def up
    rows = select_rows(<<~SQL)
      SELECT agents.id, users.browser_time_zone, approval_phones.number FROM agents
      JOIN workspaces ON workspaces.id = agents.workspace_id AND workspaces.self_serve = #{connection.quoted_true}
      JOIN workspace_memberships ON workspace_memberships.workspace_id = workspaces.id AND workspace_memberships.role = 'owner'
      JOIN users ON users.id = workspace_memberships.user_id
      LEFT JOIN approval_phones ON approval_phones.user_id = users.id AND approval_phones.confirmed_at IS NOT NULL
      WHERE agents.send_time_zone IS NULL
    SQL
    cell = ApprovalPhone.type_for_attribute(:number)
    set = rows.sum do |id, browser_zone, number|
      zone = browser_zone.presence || PhoneNumberOrder::Place.time_zone(cell.deserialize(number))
      zone ? update("UPDATE agents SET send_time_zone = #{connection.quote(zone)} WHERE id = #{id.to_i} AND send_time_zone IS NULL") : 0
    end
    say "gave #{set} agents a sending zone"
  end

  def down
  end
end
