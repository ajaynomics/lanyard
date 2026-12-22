# Absent an exact standing grant, the person approves each use. The password goes from the password manager to
# the browser on the agent's computer, never to the model: this records only
# which sign-in was used, and the sidecar, seeing `fills`, asks for the
# password once (Sidecar::SignInsController) and types it into the tab
# visit_website last opened, only in a page or frame on the saved origin.
# Its security_question step does the same with the answers saved with it,
# answering the question that page asks, and nothing when none is the same.
# Given password_fields, only those boxes get the password, so a site
# that asks for a new password twice (to set an API password, say) can save it;
# the selectors are the agent's own words, so they are kept, never the password.
class Tool::SignInWithSavedPassword < Tool
  include Tool::VaultUse
  description "Fill in a saved sign-in (see list_saved_sign_ins) on the page you last opened with visit_website " \
    "(its own tab in the screen's browser; open a sign-in page another link opened with visit_website first), in that page or a frame on the exact HTTPS origin saved in the password manager. You never see the password. Then press the page's sign-in button with the desktop tool. " \
    "The person approves it first unless the workspace approves everything or its owner has allowed this exact saved sign-in for this agent and HTTPS origin. When the site then asks a security question, use it again with step security_question: " \
    "the saved answer to that exact question is filled and sent, and you never see it. " \
    "To set a password from a saved sign-in on a page that asks for it twice (a new password and a box to confirm it), " \
    "or to put it into boxes that are not the usual sign-in boxes, name each box with password_fields: only those boxes are filled, with the password and nothing else. " \
    "Each must be a password, text, phone or number box a person can see. A number box becomes a password box first, and a text or phone box shows dots, " \
    "so the password never shows on the screen. If the page shows it anywhere else, the boxes are emptied and nothing counts as filled."
  argument :name, :string, min_length: 1, max_length: 200, description: "The sign-in's name, as list_saved_sign_ins gives it."
  argument :step, :string, required: false, enum: %w[ sign_in security_question ],
    description: "sign_in, the default: the username and password. security_question: the answer to the question on the page."
  argument :password_fields, :array, required: false, min_items: 1, max_items: 4, items: { type: "string", minLength: 1, maxLength: 200 },
    description: "For the sign_in step only: a CSS selector for each box to fill, such as the new password box and its confirm box. " \
      "Each must be a password, text, phone or number box a person can see; nothing else is filled."
  # Only Approve everything skips this card, read again at fill time; otherwise
  # the exact screen check can apply only a separate, scoped grant
  # (Invocation::SavedSignIn).
  asks :approval, always: false, every_time: true
  reaches_others
  effect :external

  # The sidecar may collect the password this long after the person approved.
  FILL_WITHIN = 5.minutes
  # The sidecar waits a minute for the password (SIGN_IN_WAIT_MS in
  # agent/server.mjs); the password manager takes 15 to 25 seconds. One
  # fetched later than this may reach nobody, so the approval is not spent
  # on it (Invocation#redeem_sign_in). It is less than the minute to allow
  # for the request's own way to Rails and back. A card from Link
  # (Invocation#redeem_card) has the same wait and the same limit.
  FETCH_WITHIN = 45.seconds

  def self.fills? = true

  SCREEN_CHECK = "exact-origin-v1".freeze

  # Keep the ID in Rails. The sidecar checks a canonical origin from these
  # exact vault addresses, and redemption requires the same metadata again.
  def self.binding(server, metadata)
    Digest::SHA256.hexdigest([ server, metadata.values_at("id", "name", "uris") ].to_json)
  end

  FIELDS_ON_QUESTION = "password_fields are for the sign_in step only, not security_question.".freeze
  RESERVED = "That sign-in belongs to your own mail or calendar account, so it can't be filled in a browser.".freeze
  GUEST_LAUNCHER_UNAVAILABLE = "This machine's browser-user launcher isn't set up.".freeze

  # Refused before anyone is asked, and again when the password is collected
  # (Invocation#redeem_sign_in), in case the account took it meanwhile.
  def refusal
    return GUEST_LAUNCHER_UNAVAILABLE if agent.computer&.guest_screen_selected?

    RESERVED if agent.reserved_sign_in?(arguments["name"])
  end

  def call(name:, step: "sign_in", password_fields: nil)
    raise Refusal, GUEST_LAUNCHER_UNAVAILABLE if agent.computer&.guest_screen_selected?
    raise Refusal, RESERVED if agent.reserved_sign_in?(name)
    raise Refusal, FIELDS_ON_QUESTION if password_fields && step != "sign_in"
    vault = DurableAssistants::Passbolt
    if step == "security_question"
      sign_in = vault.find_by_name(agent, name)
      return { signIn: sign_in.name, site: sign_in.address, step:, browser: agent.browser_without_desktop }.compact
    end

    sign_in, server = vault.screen_sign_in_choice(agent, name)
    sites = sign_in.addresses
    unless sign_in.id.present? && sites.is_a?(Array) && sites.present? && sites.all?(String)
      raise Refusal, "The saved sign-in has no usable HTTPS site in the password manager."
    end
    metadata = { "id" => sign_in.id, "name" => sign_in.name, "uris" => sites }
    { signIn: sign_in.name, site: sign_in.address, sites:, step:, passwordFields: password_fields, screenCheck: SCREEN_CHECK,
      signInBinding: { id: sign_in.id, digest: self.class.binding(server, metadata) } }.compact
  rescue DurableAssistants::Passbolt::Error => error
    raise Refusal, error.message
  end
end
