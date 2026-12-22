# A shared workspace's organization on Concourse, kept as it has it (Concourse::Install).
# One at a time per workspace, so two first calls never race.
class ConcourseSyncJob < ApplicationJob
  limits_concurrency key: ->(workspace) { workspace }, group: "concourse_sync"
  discard_on ActiveJob::DeserializationError

  def perform(workspace)
    return unless workspace.concourse_syncs?
    return Rails.logger.info("Workspace #{workspace.id}: owner not yet signed in") unless (owner_sub = workspace.owner.concourse_sub)

    members = workspace.memberships.includes(:user).reject(&:owner?).filter_map { (sub = it.user.concourse_sub) && { sub:, role: it.role } }
    slug = workspace.concourse_home || [ workspace.name.parameterize.first(40).delete_suffix("-").presence, workspace.id ].compact.join("-")
    home = DurableAssistants::Concourse::Install.workspace!(id: workspace.id, slug:, name: workspace.name, owner_sub:, members:)
    first = workspace.concourse_home.nil?
    workspace.name_concourse_home(home, by: workspace.owner, synced: true) or raise ActiveRecord::RecordInvalid, workspace
    # Agents made before it had one join it now.
    workspace.agents.each { ConcourseEnrolJob.perform_later(it) } if first
  rescue DurableAssistants::Concourse::Client::Error, ActiveRecord::RecordInvalid => error
    Rails.error.report(error, handled: true, context: { workspace_id: workspace.id })
  end
end
