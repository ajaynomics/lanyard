# Sign-up now gives a self-serve agent sending hours of 08:00 to 21:00 in her
# zone (User#take_time_zone, Agent::QUIET_HOURS). Self-serve agents made
# before, with a sending zone and no hours, take them. Hours already set stay,
# and so does an agent with no zone: hours need one, and one whose hours were
# removed on Channels has none.
class BackfillAgentsQuietHours < ActiveRecord::Migration[8.2]
  def up
    set = update(<<~SQL)
      UPDATE agents SET send_from = '08:00', send_until = '21:00'
      WHERE send_from IS NULL AND send_until IS NULL AND send_time_zone IS NOT NULL
        AND workspace_id IN (SELECT id FROM workspaces WHERE self_serve = #{connection.quoted_true})
    SQL
    say "gave #{set} agents sending hours"
  end

  def down
  end
end
