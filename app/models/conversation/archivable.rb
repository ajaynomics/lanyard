# Archiving keeps the active list short without deleting anything: an
# archived conversation is one stamp away from coming back.
module Conversation::Archivable
  extend ActiveSupport::Concern

  included do
    scope :archived, -> { where.not(archived_at: nil) }
    scope :active, -> { where(archived_at: nil) }
  end

  # Its Sprite stops, its files kept, and wakes at its next message; work still
  # running there is untouched (ComputerStopJob).
  def archive
    update!(archived_at: Time.current)
    arguments, options = agent.computer&.stop_arguments([ durable_id ].compact)
    ComputerStopJob.perform_later(agent, *arguments, **options) if arguments
  end

  # Every message, the person's or anyone's (Conversation#submit), unarchives,
  # so an archived conversation is never written to unseen.
  def unarchive
    update!(archived_at: nil) if archived?
  end

  def archived? = archived_at.present?
end
