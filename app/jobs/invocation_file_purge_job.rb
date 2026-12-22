# What a call held for the sidecar (Invocation#held_files), gone once the
# sidecar may no longer fetch it (Invocation::FILE_WITHIN). Purging an
# attachment touches its record; this one must not, since the call's
# updated_at is when FILE_WITHIN, and the week its result is kept, began.
class InvocationFilePurgeJob < ApplicationJob
  discard_on ActiveJob::DeserializationError

  def perform(invocation) = Invocation.no_touching { invocation.held_files.purge }
end
