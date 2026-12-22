module AnalyticsHelper
  # Rybbit's tag, on every page including sign-in, when the install has a
  # site. Replay is the Rybbit site's own setting; all inputs and all text stay
  # masked unconditionally.
  def rybbit_tag
    analytics = Rails.configuration.x.analytics
    return if analytics.site_id.blank? || analytics.host.blank?

    tag.script src: URI.join(analytics.host, "/api/script.js").to_s, defer: true, data: {
      site_id: analytics.site_id,
      replay_mask_all_inputs: "true",
      replay_mask_input_options: { password: true, email: true }.to_json,
      replay_mask_text_selectors: [ "*" ].to_json
    }
  end
end
