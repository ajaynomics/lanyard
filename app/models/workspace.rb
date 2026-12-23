# The boundary for everything an agent can reach (docs/design/workspaces.md).
# Every agent belongs to one. Each person has a personal one, which they own;
# a shared one has a name, one owner and any number of members, who all reach
# its agents and threads alike.
class Workspace < ApplicationRecord
  include SizesComputers
  include VaultUser
  include SharedInstructions
  include ToolSwitches
  include Deletable
  include Exportable

  # Existing installs continue to create and use accountless workspaces.
  belongs_to :account, optional: true, inverse_of: :workspaces

  has_many :memberships, dependent: :destroy
  has_many :invitations, dependent: :destroy
  has_many :members, through: :memberships, source: :user
  has_one :owner_membership, -> { owner }, class_name: "Workspace::Membership"
  has_one :owner, through: :owner_membership, source: :user
  has_many :agents, dependent: :restrict_with_exception
  has_many :agent_setups, dependent: :restrict_with_exception
  has_many :conversations, through: :agents, source: :conversations
  has_many :payment_requests, through: :conversations
  has_many :invocations, through: :conversations
  has_many :outbound_calls, through: :invocations
  has_many :messages, through: :conversations
  has_many :helpers, through: :conversations
  has_many :workflow_runs, through: :conversations
  has_many :permissions, through: :agents
  has_many :approval_changes
  has_many :saved_sign_in_grants, dependent: :delete_all
  has_many :credentials, as: :owner, dependent: :destroy
  has_many :gmail_inboxes, through: :agents
  # Its connectors: for all its agents, and each conversation's own (Conversation#connectors).
  has_many :mcp_servers, -> { order(:name) }, dependent: :destroy
  # Whose model account its agents' calls are billed to (docs/billing.md):
  # none, the install's, as before workspaces chose; itself; or another
  # workspace, which only someone who owns both chooses (Workspaces::PayersController).
  belongs_to :payer, class_name: "Workspace", optional: true
  # What its agents' calls used, whoever paid; never what another's used, even one it pays for.
  has_many :model_usages, dependent: :delete_all
  has_many :pilot_budgets, through: :agents
  # Its own address and key for an install connector. Its connector goes with the workspace, so nothing is left to follow.
  has_many :install_connectors, dependent: :delete_all
  # The install it came from, when it came in whole (docs/import.md).
  has_one :import, dependent: :destroy
  has_many :concourse_agents, through: :agents
  # Its Campfire rooms' loop holds.
  has_many :campfire_rooms, dependent: :delete_all
  # Who answers which outside contact (Workspace::ContactRoute).
  has_many :contact_routes, -> { order(:contact) }, dependent: :delete_all
  has_many :outbound_contacts, dependent: :delete_all
  # Its own mail domain, server and catch-all box, which the install's
  # operator sets (Workspace::MailDomain); none, the install's.
  has_one :mail_domain, dependent: :delete

  # Its Concourse home network, where a join is ordinary; elsewhere an identity
  # is a bridge its owner approves (ConcourseAgent::Bridge). None, as before
  # workspaces had one: every join is ordinary.
  normalizes :concourse_home, with: -> { it.strip.presence }
  validates :concourse_home, format: { with: /\A[a-zA-Z0-9_-]{1,100}\z/, message: "must be an organization’s name on Concourse, such as acme" }, allow_nil: true

  # Its own Campfire (docs/campfire.md, "A workspace's own Campfire"), and the
  # vault entry its administrator signs in with; none, the install's.
  normalizes :campfire_url, with: -> { it.strip.delete_suffix("/").presence }

  encrypts_content :campfire_url, :instructions

  normalizes :campfire_vault_entry, with: -> { it.squish.presence }
  validates :campfire_url, format: { with: %r{\Ahttps?://[^\s/]+(/\S*)?\z}, message: "must be an address like https://chat.example.com" }, allow_nil: true
  validates :campfire_vault_entry, length: { maximum: 200 }

  # The vault entry of its own voip.ms account, which its agents text through
  # (docs/phone.md, "A workspace's own voip.ms account"); none, the install's.
  normalizes :voipms_vault_entry, with: -> { it.squish.presence }
  validates :voipms_vault_entry, length: { maximum: 200 }

  # The line its agents call from (Tool::PlaceCall): the digits of a number
  # the voice gateway holds, one workspace's alone. None, no calls: never the
  # install's line or another workspace's. Only the install's operator sets it.
  normalizes :phone_line, with: -> { it.gsub(/[\s().-]/, "").delete_prefix("+").presence }
  validates :phone_line, format: { with: /\A[1-9][0-9]{6,14}\z/ }, uniqueness: true, allow_nil: true

  # Its owner's approval policy; none, the install's (Workspace::ApprovalPolicy).
  normalizes :approval_policy, with: -> { it.presence }
  validates :approval_policy, inclusion: { in: ->(workspace) { ApprovalPolicy.choices_for(workspace).keys } }, allow_nil: true,
    if: :will_save_change_to_approval_policy?

  # Its own name, colour and link host (Brand). Its owner sets the name and
  # colour, on its page; the name stays short enough for the header. Only the
  # install's operator sets the host, in a console: it must be one the
  # install answers on.
  APP_NAME_LIMIT = 40
  normalizes :app_name, with: -> { it.squish.presence }
  normalizes :link_host, with: -> { it.strip.downcase.delete_suffix(".").presence }
  validates :app_name, length: { maximum: APP_NAME_LIMIT }
  # Its model limits only narrow the install's (ModelLimits).
  validate(if: :will_save_change_to_model_limits?) { errors.add(:model_limits, ModelLimits::INVALID) unless ModelLimits.valid?(model_limits) }
  validates :accent_hue, numericality: { only_integer: true, in: 0..360, message: "must be a hue from 0 to 360" }, allow_nil: true
  validates :link_host, inclusion: { in: ->(_) { DurableAssistants.public_hosts }, message: "must be a name this install answers on: APP__URL’s or one of APP__REDIRECTS" }, allow_nil: true

  # Put on the AI gateway's models alone, or taken off them, by an admin
  # (AiGateway): each agent moves to the same model on its new side, as a new
  # one would start (AiGateway.counterpart), so its next call isn't refused.
  after_update(if: :saved_change_to_gateway_only?) do
    agents.find_each { |agent| (model = AiGateway.counterpart(agent.model, self)) && agent.update!(model: model) }
  end

  scope :shared, -> { where(personal: false) }
  # As the agents list groups them: the person's own first, then the shared ones by name.
  scope :personal_first, -> { order(personal: :desc, name: :asc, id: :asc) }

  # A personal one may be blank, going by its person's name; neither is longer than the form allows.
  validates :name, presence: true, unless: :personal?
  validates :name, length: { maximum: 100 }

  # A self-serve workspace's spend this UTC month at or over
  # APP__SELF_SERVE_MONTHLY_COST_CENTS: its model spend (ModelUsage#cost, the
  # catalogue's estimate) and its calls at cost (OutboundCall#cost_cents, at
  # config/voice.yml's rates). Asked afresh each time, so
  # the new month frees it with nothing stored to undo.
  # at: as it stood then, from the spend recorded by then in that month.
  def over_monthly_ceiling?(at: Time.current)
    return false unless self_serve? && (ceiling = DurableAssistants.config(:app, :self_serve_monthly_cost_cents))
    month = at.utc.beginning_of_month..at
    (model_usages.during(month).sum(:cost) * 100) + outbound_calls.where(created_at: month).cost_cents >= ceiling
  end

  # Its agents' Sprites, unless an agent sets its own (Computer#size).
  sizes_computers cpus: :computer_cpus, memory_mib: :computer_memory_mib, disk_mib: :computer_disk_mib

  # A shared workspace, named, which its maker owns: from New workspace, or an agent's make_workspace.
  def self.make(name:, owner:, source: nil)
    new(name: name, self_serve: source&.self_serve? == true).tap do |workspace|
      workspace.memberships.build(user: owner, role: "owner")
      workspace.save
    end
  end

  # An email a shared workspace lets in: one invited to it with an admin's yes, or a member's.
  def self.admits?(email)
    Invitation.approved.exists?(email: email) || shared.joins(:members).exists?(users: { email: email }) # tenancy-ok: admission asks of every workspace
  end

  def member?(user) = memberships.exists?(user: user)

  # How many agents `user` may have here: the install's self-serve limit
  # (APP__SELF_SERVE_AGENT_LIMIT), or nil, no limit, for a team, an admin, or
  # an install that sets none. The cap on a new agent counts against it, and
  # a starter told of New agent is one whose person may make another.
  def agent_limit_for(user) = (DurableAssistants.config(:app, :self_serve_agent_limit) if self_serve? && !user&.admin?)

  # Whether the first send to anyone new waits for a person here, whoever asked (Workspace::NewRecipients): in a
  # self-serve workspace whose owner signed up at or after the install's APP__NEW_RECIPIENTS_ASK_SINCE. Nobody from before.
  def asks_new_recipients?
    since = DurableAssistants.config(:app, :new_recipients_ask_since)
    self_serve? && since.present? && owner.present? && owner.created_at >= Time.iso8601(since)
  end

  # Whether a contact is a member's own address or number (Workspace::Membership#contacts).
  def member_contact?(contact) = contact.present? && memberships.includes(:user).any? { it.contacts.include?(contact) }

  def broadcast_reporting_tree
    Turbo::StreamsChannel.broadcast_update_to [ self, :conversations ],
      target: ActionView::RecordIdentifier.dom_id(self, :tree_revision), partial: "conversations/tree_revision"
  end

  # Whether this person may invite people into it: its owner, when it is shared,
  # on an install that lets more than one person in (Invitation refuses the rest).
  # Its invite form and the agents list's Invite people… both ask it, so the two
  # never disagree; the list's loaded memberships answer without a query per group.
  def invites_from?(person)
    !personal? && !Admission.owner && managed_by?(person)
  end

  # Whether the person is its owner or one of its admins (Workspace::Membership#manages?).
  def managed_by?(person) = memberships.any? { it.user_id == person.id && it.manages? }

  # Whether the person is its owner. Uses loaded memberships when present so
  # the agents list answers without a query per workspace.
  def owned_by?(person)
    return false if person.nil?
    memberships.loaded? ? memberships.any? { it.user_id == person.id && it.owner? } : owner == person
  end

  # While the install lets anyone in, the invitations one person's own
  # approval emails out in a day, whichever workspaces they make them from:
  # past it, an install admin says yes, as on a closed install, so nobody who
  # signs up can have the install email anyone.
  OPEN_INVITATIONS_PER_PERSON_PER_DAY = 10

  # Its owner or an admin invites an email, from its page or through an agent.
  # An install admin's invitation (`admin`), or, while the install lets anyone
  # in, one of the inviter's first OPEN_INVITATIONS_PER_PERSON_PER_DAY that
  # day, is approved as it is
  # made, and emailed; approved, it stays so if the install closes, as an
  # admin's does (the email has gone), until its managers cancel it. Someone
  # the install already lets in, or an admin's invitee who has signed in
  # before, joins at once, and the invitation, accepted, is gone.
  def invite(email, by:, admin: by.admin?)
    invitations.new(email: email, inviter: by).tap do |invitation|
      next unless invitation.save
      if (person = invitation.invitee) && (admin || Admission.admits?(person.email))
        invitation.accept(person)
      elsif admin || approves_while_open?(by)
        invitation.approve(by: by)
      else
        invitation.ask_admins
      end
    end
  end

  # How its agents' calls that ask for approval are treated (Agent#allows?).
  def approvals = ApprovalPolicy.of(self)

  def asks_own_instruction_change?
    own_instruction_approval.nil? ? DurableAssistants.own_instruction_approval != false : own_instruction_approval
  end

  # What its agents' Sprites are made with when an agent sets none of its own.
  def computer_size = Computer::Size.resolve(own_size)

  # The install's connectors as this workspace has them: its own address and
  # key where it set them, otherwise the install's, whose key only a workspace
  # the install's owner owns may use (McpServer.install_for, #168).
  def install_entries
    own = install_connectors.index_by(&:name)
    McpServer.install_entries.to_h do |name, entry|
      [ name, own[name]&.over(entry) || (installs_keys? ? entry : entry.except(:api_key)) ]
    end
  end

  # The install's own keys are its owner's: a person who isn't must not reach
  # what that key reaches (a CRM, say) through a workspace of their own.
  def installs_keys? = owner&.install_owner? == true

  # One of the install's connectors with no install key at all (each agent acting
  # as itself, say), here, where the install's owner doesn't own it: nothing is
  # kept from the workspace, which has it once it has a key of its own (#241).
  def awaits_own_key?(name) = !installs_keys? && McpServer.install_entries.dig(name, :api_key).blank?

  # Turning one of the install's connectors on is its owner's choice, or the
  # install's owner's in a workspace they are in.
  def turns_on_install_connectors?(user) = user == owner || (user.install_owner? && member?(user))

  # The install's Concourse takes it in, through the install's caller: every workspace, but a self-serve one
  # only on an open sign-up install, whose Concourse is its own. On a listed install a self-serve
  # workspace is someone let in from its waitlist (Admission.self_serve?), and the Concourse is someone else's.
  # Its organization (concourse_syncs?) and its concourse_ tools
  # (Tool::Catalog.self_serve_off) both follow from this.
  def concourse_member?
    DurableAssistants::Concourse::Install.configured? && (!self_serve? || Admission.open_sign_up?)
  end

  # Its organization on Concourse follows its name, owner and members (ConcourseSyncJob),
  # until its owner names a home, or none.
  after_update_commit :sync_concourse, if: :saved_change_to_name?
  def concourse_syncs? = !personal? && concourse_member? && concourse_home_named_at.nil?

  def sync_concourse = (ConcourseSyncJob.perform_later(self) if concourse_syncs?)

  # The install named its home and still keeps it: its agents join that organization (ConcourseEnrolJob)
  # and move with it (Agent::Movable).
  def concourse_kept? = concourse_home? && concourse_syncs?

  # Names the home network, or none. No identity that spoke stops: each one
  # outside the new home is a bridge, approved by whoever named it. A person
  # naming it, or none, ends the install's keeping it (concourse_syncs?).
  def name_concourse_home(network, by:, synced: false)
    speaking = concourse_agents.reject(&:waiting_for_owner?)
    transaction do
      update(concourse_home: network, concourse_home_named_at: (Time.current unless synced)) or raise ActiveRecord::Rollback
      speaking.map(&:reload).each { it.approve_bridge(by) if it.waiting_for_owner? }
      true
    end || false
  end

  # Its own Campfire, its administrator read from the vault as `agent` when
  # needed; without one, the install's.
  def campfire(as:)
    return DurableAssistants::Campfire.install unless campfire_url
    DurableAssistants::Campfire::Site.new(campfire_url, (-> { campfire_sign_in(as) } if campfire_vault_entry))
  end

  # Its own voip.ms account, read from the vault as `agent` when a text is
  # sent or looked up; without one, nil: the install's.
  def voipms_account(as:) = (DurableAssistants::Voipms::Account.new(voipms_vault_entry, as) if voipms_vault_entry)

  # Whether its agents text through the same voip.ms account as `other`'s: the
  # install's for both, or one entry, named as the vault matches names.
  def same_voipms_account?(other) = voipms_vault_entry&.downcase == other.voipms_vault_entry&.downcase

  # Whether any of its agents can text (has a number and a voip.ms account).
  def texts? = agents.any?(&:texts?)

  # The member this agent may not reach at any of these addresses or numbers:
  # one whose only contact here is another of its agents (Membership#sole_contact).
  def barred_member(agent, contacts)
    wanted = Workspace::Contact.all(contacts)
    return if wanted.empty?
    memberships.where.not(sole_contact_id: [ nil, agent.id ]).includes(:user, :sole_contact).find { it.contacts.intersect?(wanted) }
  end

  # The agent that answers this sender here, where the owner routed them.
  def answerer_for(sender) = Workspace::Contact.normalize(sender)&.then { contact_routes.find_by(contact: it)&.agent }

  # Where its agents' addresses are: its own domain, or the install's.
  def agents_mail_domain = mail_domain&.domain || DurableAssistants::Email.domain

  # Its agents have addresses at its own domain, or where the install has email.
  def agents_mail? = mail_domain.present? || DurableAssistants::Email.configured?

  def brand = Brand.new(self)

  # A personal workspace goes by its person's name.
  def to_s = name.presence || owner.to_s

  # Its name until a rename is saved, so a refused one is not shown as its name.
  def saved_name = name_was.presence || owner.to_s


  # Lent the install's sign-in (Subscriptions::LendingsController): what its
  # agents, or `only` that one, were sent while they had no plan goes now
  # (Conversation#deliver_held_for_plan). Its own agents only.
  def deliver_held_for_plan(only = nil)
    Conversation.where(agent: only ? agents.where(id: only) : agents, failure: Conversation::Failure::PLAN_NEEDED).find_each(&:deliver_held_for_plan) # tenancy-ok: this workspace's own agents
  end

  private
    # Counted where Rails' rate_limit counts (the cache), per inviter and each
    # time one is approved, so neither another workspace nor cancelling an
    # invitation gives an email back.
    def approves_while_open?(inviter)
      Admission.open_sign_up? &&
        Rails.cache.increment("users/#{inviter.id}/open_invitations", 1, expires_in: 1.day).to_i <= OPEN_INVITATIONS_PER_PERSON_PER_DAY
    end

    # Read from the vault for each sign-in, never kept. The entry must be saved
    # for this Campfire's host, as a mail account's is for its server, so a
    # sign-in for another site never goes there.
    def campfire_sign_in(agent)
      entry = DurableAssistants::Passbolt.sign_in_by_name(agent, campfire_vault_entry)
      host = URI(campfire_url).host
      raise DurableAssistants::Campfire::Error, "#{campfire_vault_entry} is saved for #{entry.host || "no address"}, not #{host}, so it is not sent there." unless entry.host == host
      raise DurableAssistants::Campfire::Error, "#{campfire_vault_entry} has no email and password saved." if entry.username.blank? || entry.password.blank?
      [ entry.username, entry.password ]
    rescue DurableAssistants::Passbolt::Error => error
      raise DurableAssistants::Campfire::Error, error.message
    end
end
