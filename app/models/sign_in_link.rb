# A one-time link for someone outside the install (a client's lawyer, say),
# or the owner herself by text or email, to put a sign-in into one empty
# vault entry, or a new one when the agent gave its site, so it never passes
# through an agent or a chat (Tool::AskOutsideForSignIn, docs/passwords.md).
# The agent asks for it and the person approves each one; the agent sends it on.
# Security answers typed with it go to the vault with the sign-in. Files
# attached to it are sealed in this row (`files`), never shown back, and
# reach only the agent's computer (Tool::SaveSignInFile).
#
# Only its token's digest is kept. Opening it only shows the form, since mail
# scanners fetch links; the first submit uses it up before anything is
# written, so a second, even at the same moment, writes nothing. It lasts 30
# minutes, and ends sooner when the person revokes it. What the visitor types
# goes from that one request to the vault (DurableAssistants::Passbolt.fill),
# never to the database, a job, the log or the thread; the agent hears only
# whether the entry was filled.
class SignInLink < ApplicationRecord
  encrypts_content :name, :address
  serialize :files, coder: JSON
  encrypts :files, support_unencrypted_data: false
  self.filter_attributes += %i[ files ]

  LASTS = 30.minutes
  # How long a write begun just before the end may still take: passbolt-save's
  # own limit, with room. Only then is a link used with no outcome lost.
  WRITE_LIMIT = 1.minute
  OUTCOMES = %w[ filled failed revoked expired lost ].freeze
  # What one link may carry: a requisition or a card's photos, not an archive.
  MOST_FILES = 5
  MOST_BYTES = 10.megabytes
  MOST_ANSWERS = 3

  belongs_to :conversation
  belongs_to :invocation
  belongs_to :revoked_by, class_name: "User", optional: true

  validates :outcome, inclusion: { in: OUTCOMES }, allow_nil: true
  delegate :agent, to: :conversation

  # Its card in the thread shows where it stands.
  after_commit -> { invocation.show }, on: :update, if: :saved_change_to_outcome?

  class << self
    # The link and its token, which nothing here keeps.
    def issue!(invocation, entry_id:, name:, address: nil)
      token = SecureRandom.base58(40)
      link = invocation.conversation.sign_in_links.create!(invocation: invocation, entry_id: entry_id, name: name, address: address,
        token_digest: digest(token), expires_at: LASTS.from_now)
      SignInLinkExpiryJob.set(wait_until: link.expires_at + WRITE_LIMIT).perform_later(link)
      [ link, token ]
    end

    def find_by_token(token)
      return unless token.is_a?(String) && token.match?(/\A[A-Za-z0-9]{32,64}\z/)
      find_by(token_digest: digest(token)) # tenancy-ok: the token is the whole of a visitor's claim, and names one link
    end

    def digest(value) = Digest::SHA256.hexdigest(value.to_s)

    # Why these uploads can't go with a link, or nil when they can.
    def files_refusal(uploads)
      if uploads.size > MOST_FILES then "Attach up to #{MOST_FILES} files."
      elsif uploads.sum(&:size) > MOST_BYTES then "Attach up to #{MOST_BYTES / 1.megabyte} MB in all."
      end
    end
  end

  def open? = used_at.nil? && outcome.nil? && expires_at.future?

  # Why it no longer takes a sign-in, or nil while it does.
  def why_refused
    if outcome == "revoked" then :revoked
    elsif used_at then :used
    elsif outcome == "expired" || !expires_at.future? then :expired
    end
  end

  # Uses it up, in one update, before anything is written: of two submits at
  # once only one gets true.
  def claim
    now = Time.current
    claimed = conversation.sign_in_links.where(id: id, used_at: nil, outcome: nil).where(expires_at: now..)
      .update_all(used_at: now, updated_at: now) == 1
    reload if claimed
    claimed
  end

  # Writes what the visitor typed into the entry, or a new one, once:
  # "filled", "failed", or nil when the link was not open to it. A failed
  # write is not retried through this link; the person sends a new one. Files
  # are kept only with a sign-in that was saved.
  def fill(username:, password:, account: nil, answers: [], files: [])
    return unless claim
    if entry_id
      DurableAssistants::Passbolt.fill(agent, entry_id, username:, password:, account:, answers:)
    else
      DurableAssistants::Passbolt.save(agent, name:, address:, username:, password:, account:, answers:, report: false)
    end
    self.files = files.map { sealed(it) }.presence
    finish("filled")
  rescue => error
    # Reported by its class alone: its message might quote what was typed.
    context = { sign_in_link_id: id }.merge(error.is_a?(DurableAssistants::Passbolt::Error) ? error.report_context.to_h : {})
    Rails.error.report(RuntimeError.new("A sign-in link's write failed (#{error.class})"), handled: true, context:)
    finish("failed")
  end

  def revoke(by:)
    revoked = with_lock { open? && update!(outcome: "revoked", revoked_by: by) }
    tell if revoked
    revoked
  end

  # Past its end (SignInLinkExpiryJob): unused, it expired; used with no
  # outcome, its write was cut off and nobody knows whether it landed.
  def expire
    ended = with_lock do
      next false if outcome || expires_at.after?(Time.current) || used_at&.after?(WRITE_LIMIT.ago)
      update!(outcome: used_at ? "lost" : "expired")
    end
    tell if ended
  end

  # What the agent is told: whether the entry was filled, never with what.
  def report
    case outcome
    when "filled" then "The sign-in link for #{name} was filled: the entry now has a sign-in. Use it with sign_in_with_saved_password.#{attached}"
    when "failed" then "The sign-in link for #{name} was not filled: what was typed could not be saved to the password manager, " \
      "and the link is used up. Ask the person whether to send a new one."
    when "revoked" then "The sign-in link for #{name} was not filled: #{revoked_by&.name || "the person"} revoked it."
    when "expired" then "The sign-in link for #{name} expired unused: nobody filled it within #{LASTS.inspect}."
    when "lost" then "The sign-in link for #{name} was used, but whether the entry was filled is not known. " \
      "Ask the person to check it in the password manager."
    end
  end

  # An attached file's bytes, by its name, or nil.
  def file_named(name) = Array(files).find { it["name"] == name }

  private
    def sealed(upload)
      name = ActiveStorage::Filename.new(upload.original_filename.to_s).sanitized.first(200).presence || "file"
      { "name" => name, "type" => upload.content_type.to_s.first(100), "size" => upload.size,
        "data" => Base64.strict_encode64(upload.read) }
    end

    def attached
      return if files.blank?
      " The person also attached #{files.size == 1 ? "a file" : "#{files.size} files"}: #{files.pluck("name").join(", ")}. " \
        "Save one on your computer with save_sign_in_file when you need it."
    end

    def finish(result)
      update!(outcome: result)
      tell
      result
    end

    # Once, by its request id: a retry is the same message.
    def tell = SignInLinkReportJob.perform_later(self)
end
