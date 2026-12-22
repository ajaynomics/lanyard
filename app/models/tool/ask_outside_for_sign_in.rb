# How an agent gets a sign-in from someone outside the install (a client's
# lawyer, say) without it passing through the agent or a chat: a one-time
# link to a page where they type it straight into one empty vault entry
# (SignInLink). The agent sends the link on itself and hears later only
# whether the entry was filled.
#
# The link lets a stranger write into the vault, so the person approves every
# one, never "Always", even where the install approves everything. Only an
# entry shared with the agent and still empty gets one: a saved password is
# never overwritten. With no entry by that name and its site given, the link
# makes a new one, as ask_for_sign_in's form does (Ask #5, secure forms).
class Tool::AskOutsideForSignIn < Tool
  include Tool::VaultUse
  description "Get a one-time link for someone outside (a client, their lawyer), or the person by text or email, to type a sign-in " \
    "straight into the password manager, so it never passes through you or a chat. The form also takes security questions " \
    "with their answers, and files (a requisition, a card's photo). Name an entry shared with you that has no password yet, " \
    "or give site to make a new one. Send them the link yourself. It works once and lasts 30 minutes. " \
    "You are told later whether it was filled and the names of any files, never what was typed; save a file on your " \
    "computer with save_sign_in_file. The person approves it first, every time."
  argument :name, :string, min_length: 1, max_length: 200, description: "The entry's name, as list_saved_sign_ins gives it, or what to call a new one."
  argument :site, :string, required: false, max_length: 500, pattern: "^https://[^\\s/@]+(/\\S*)?$",
    description: "For a new entry only: the sign-in page's https address."
  argument :to, :string, required: false, max_length: 200, description: "Who you will send the link to, for the person approving."
  asks :approval, even_approving_everything: true
  reaches_others
  effect :external

  NOT_EMPTY = "already has a password, and a link never overwrites one. If it should change, the person must empty it " \
    "first in the password manager, then ask again."

  def self.available? = DurableAssistants::Passbolt.url.present?

  def permitted? = DurableAssistants::Passbolt.configured?(agent)

  # Its own mail or calendar account's sign-in is the app's to use (Agent#reserved_sign_in?).
  def refusal = (Tool::SignInWithSavedPassword::RESERVED.sub("filled in a browser", "filled from a link") if agent.reserved_sign_in?(arguments["name"]))

  def approval_title(arguments)
    "Let #{arguments["to"].presence || "someone outside"} fill the sign-in #{arguments["name"]}?"
  end

  def approval_note(arguments)
    into = arguments["site"].present? ? "this entry, or a new one for #{arguments["site"]}," : "this empty entry,"
    "A link anyone holding it can use once, within #{SignInLink::LASTS.inspect}, to save a username, password and security " \
      "answers into #{into} and attach files. #{agent} sends it on, never sees what is typed, and can save the files on its " \
      "computer. You can revoke it from this thread."
  end

  def call(name:, site: nil, **)
    raise Refusal, refusal if refusal
    vault = DurableAssistants::Passbolt
    found = vault.sign_ins(agent).find { it.name.casecmp?(name) }
    raise Refusal, "Nothing called #{name} is shared with the agents. To make a new one, give its site." unless found || site
    raise Refusal, "#{found.name} #{NOT_EMPTY}" if found && vault.sign_in(agent, found.id).password.present?
    link, token = SignInLink.issue!(invocation, entry_id: found&.id, name: found&.name || name, address: (site unless found))
    { link: URI.join(DurableAssistants.config(:app, :url).to_s, Rails.application.routes.url_helpers.sign_in_link_path(token)).to_s,
      expiresAt: link.expires_at.iso8601 }
  rescue DurableAssistants::Passbolt::Error => error
    raise Refusal, error.message
  end
end
