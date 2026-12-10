# Lines became each workspace's own (Workspace#phone_line). Before, the gateway
# called from one line for the whole install, and only the agent bound to voice
# (VOICE__AGENT_ID) could call. That agent's workspace keeps the line, named
# once by VOICE__PHONE_LINE, so its calls go on as before the deploy. With
# either unset, or the workspace already holding a line, or another workspace
# holding this one, nothing changes and it says why.
class GiveTheVoiceWorkspaceItsPhoneLine < ActiveRecord::Migration[8.2]
  def up
    voice = Rails.configuration.x.voice || {}
    line = voice[:phone_line].to_s.gsub(/[\s().+-]/, "").presence
    agent_id = Integer(voice[:agent_id].to_s, 10, exception: false)
    return say("no VOICE__PHONE_LINE or VOICE__AGENT_ID: no workspace was given a line") unless line && agent_id
    return say("VOICE__PHONE_LINE is not digits in international form: no workspace was given a line") unless line.match?(/\A[1-9][0-9]{6,14}\z/)

    workspace_id = select_value("SELECT workspace_id FROM agents WHERE id = #{connection.quote(agent_id)}")
    return say("no agent #{agent_id}: no workspace was given a line") unless workspace_id
    return say("another workspace already holds the line") if select_value("SELECT 1 FROM workspaces WHERE phone_line = #{connection.quote(line)}")

    given = update("UPDATE workspaces SET phone_line = #{connection.quote(line)} WHERE id = #{connection.quote(workspace_id)} AND phone_line IS NULL")
    say(given == 1 ? "workspace #{workspace_id} calls from the install's line" : "workspace #{workspace_id} already has a line, kept")
  end

  # Taking the column away (20261204180000) takes the line with it.
  def down = nil
end
