module Sidecar
  # An operator signal from the sidecar (a broken Claude route),
  # carried over the existing authenticated callback channel so GlitchTip's DSN
  # never leaves Rails. No tenant scope: nothing here belongs to a workspace.
  class ErrorsController < PrivateController
    CATEGORIES = %w[
      claude_route_refused
      claude_route_capped
      final_sync_exhausted
      final_frame_exhausted
      notifier_watch_failed
      continue_after_stop_failed
      helper_start_rejected
      helper_report_rejected
      helper_report_exhausted
      notes_read_failed
      notes_mirror_failed
      retained_sprite_failed
      notifier_read_failed
      helper_mirror_failed
      sprite_image_report_failed
      sprite_wake_failed
      credential_read_failed
      permission_check_failed
      model_turn_failed
      rails_invoke_failed
      forget_failed
    ].freeze
    MAX_MESSAGE = 200

    class SidecarError < StandardError; end

    def create
      data = request.request_parameters
      category = data["category"]
      message = data["message"]
      unless category.is_a?(String) && CATEGORIES.include?(category) && message.is_a?(String) && message.strip.present?
        # Refused, the sidecar's error would reach no one, so the refusal is
        # reported: its category only when it is one's shape, never its message.
        Rails.error.report(SidecarError.new("sidecar error report refused"), handled: true, severity: :error,
          context: { category: category.to_s[/\A[a-z_]{1,64}\z/] })
        return head :unprocessable_entity
      end

      # One GlitchTip issue per category, and per class and status where the report has them (a failed model
      # turn's provider error type and HTTP status): its message carries ids and counts. sentry-rails takes no
      # fingerprint from the context, so the scope carries it; without a DSN the scope is nil. Its tags are only
      # context[:tags], which it takes out of the context: the grouping goes in both, as text, to search by.
      grouped = { category: category, class: (data["class"] if data["class"].is_a?(String) && data["class"].match?(/\A[\w.-]{1,64}\z/)),
        status: (data["status"] if data["status"].is_a?(Integer) && data["status"].between?(100, 599)) }.compact
      Sentry.with_scope do |scope|
        scope&.set_fingerprint([ "sidecar_error", *grouped.values.map(&:to_s) ])
        Rails.error.report(SidecarError.new(message.strip.first(MAX_MESSAGE)), handled: true, severity: :error,
          context: grouped.merge(tags: grouped.transform_values(&:to_s)))
      end
      head :no_content
    end
  end
end
