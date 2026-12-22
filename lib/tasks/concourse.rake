# Concourse upkeep the operator runs.
#
#   bin/rails concourse:follow_again TASKS=<task id>,<task id> [CONFIRM=yes]
namespace :concourse do
  # The one-time pass for sent tasks ended before their answers arrived
  # (ConcourseAgent#follow, Lanyard GlitchTip #2612): lists each named one,
  # its kept state and how many of its messages it has delivered. With
  # CONFIRM=yes, follows each again through its own identity
  # (ConcourseAgent#follow_again) and says how many it has delivered now.
  # Prints ids, states and counts, never words.
  desc "List (or, with CONFIRM=yes, follow again) the sent Concourse tasks named in TASKS="
  task follow_again: :environment do
    ids = ENV["TASKS"].to_s.split(",").map(&:strip).compact_blank.uniq
    abort "Name the sent tasks: TASKS=<task id>,<task id>" if ids.empty?

    apply = ENV["CONFIRM"] == "yes"
    sent = PeerTask.outbound.where(task_id: ids).index_by(&:task_id) # tenancy-ok: the operator names the tasks
    ids.each do |id|
      peer_task = sent[id] or next puts "Task #{id}: no sent task here by that id"
      before = peer_task.delivered_ids.size
      next puts "Task #{id} (#{peer_task.state}): #{before} delivered; would follow it again (CONFIRM=yes does)" unless apply
      channel = peer_task.channel or next puts "Task #{id}: skipped: its identity is no longer connected"

      channel.follow_again([ id ])
      peer_task.reload
      puts "Task #{id} (#{peer_task.state}): #{before} delivered, now #{peer_task.delivered_ids.size}"
    end
  end
end
