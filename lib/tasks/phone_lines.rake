# Gives a workspace the line its agents call from (Workspace#phone_line,
# docs/phone.md), or takes it away with LINE blank. Only the install's
# operator runs it: no screen sets a line, and nobody edits the database.
#
#   WORKSPACE=<id> LINE=16135550100 bin/rails workspaces:phone_line
namespace :workspaces do
  desc "Give a workspace the phone line its agents call from, or take it away (LINE= blank)"
  task phone_line: :environment do
    abort "WORKSPACE= names the workspace" if ENV["WORKSPACE"].blank?
    abort "LINE= names the line, or is blank to take it away" unless ENV.key?("LINE")
    workspace = Workspace.find_by(id: ENV["WORKSPACE"]) or abort "No workspace #{ENV["WORKSPACE"]}" # tenancy-ok: the operator names the workspace
    workspace.update(phone_line: ENV["LINE"]) or abort "Line not set: #{workspace.errors.full_messages.to_sentence}"
    puts workspace.phone_line ? "Workspace #{workspace.id} calls from #{workspace.phone_line}." : "Workspace #{workspace.id} has no line: its agents can't call."
  end
end
