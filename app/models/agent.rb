class Agent < ApplicationRecord
  include Pausable
  include LinkedCalendar
  include PhonePool
  include Movable, Reporting, Assignable

  # Sending hours, gone ("No quiet hours"); the columns go in a later deploy.
  self.ignored_columns += %w[ send_from send_until send_time_zone ]

  # Every level pi-ai knows, in order, as people read them. Which of them a
  # model supports is pi-ai's fact (ModelCatalog); the sidecar runs a model at
  # its nearest supported level, so a level is never a reason to refuse an agent.
  THINKING_LEVEL_NAMES = { "off" => "Off", "minimal" => "Minimal", "low" => "Low", "medium" => "Medium",
                           "high" => "High", "xhigh" => "Extra high", "max" => "Maximum" }.freeze
  THINKING_LEVELS = THINKING_LEVEL_NAMES.keys.freeze
  TOOL_LIMIT = 59 # leave five of the sidecar's 64 places free for tool_search to fill
  SIDECAR_TOOLS = JSON.parse(Rails.root.join("agent/own-tools.json").read).freeze
  LOOKUP_LIMIT = 1024 # the most lookup tools it takes beside them (agent/runtime.mjs)
  TOOL_WARNING = 56 # where its settings start saying what to turn off
  # The sidecar's built-in abilities, as the agent's settings describe them. Not
  # tools: Rails has no code for them, it only says whether the agent has them.
  CAPABILITY_DESCRIPTIONS = {
    "codemode" => [ "Code", "Writes and runs short scripts that call several tools at once." ],
    "subagents" => [ "Helpers", "Hands a self-contained piece of work to a helper that reports back." ],
    "web_search" => [ "Web search", "Searches the web and cites its sources." ],
    "steps" => [ "Checklist", "Shows a short checklist of its steps while it works." ]
  }.freeze

  belongs_to :user
  # Its workspace, for life. People reach it through the workspace; `user` is
  # only who made it.
  belongs_to :workspace
  # The agent that now takes this one's mail, set when it replaced this one
  # (docs/email.md). One step only: neither end may forward further.
  belongs_to :mail_to_agent, class_name: "Agent", optional: true
  has_many :mail_from_agents, class_name: "Agent", foreign_key: :mail_to_agent_id, inverse_of: :mail_to_agent
  # Its own Passbolt user's key, entered by whoever made that user, so what it
  # saves and reads in the vault is its own (DurableAssistants::Passbolt).
  encrypts :passbolt_private_key, :passbolt_passphrase, :caldav_password, support_unencrypted_data: false
  has_many :revisions, dependent: :delete_all
  # An agent is one thread (CONTEXT.md): `conversation` is it. Any others are
  # branches made before they were dropped, kept for the installs that have them.
  has_many :conversations, dependent: :destroy
  has_many :sign_in_links, through: :conversations
  has_many :submissions, through: :conversations
  has_one :conversation, -> { where(parent_id: nil) }, inverse_of: :agent
  has_one :workspace_setup, class_name: "Workspace::AgentSetup", inverse_of: :agent
  has_many :notification_preferences, class_name: "Agent::NotificationPreference", dependent: :delete_all, inverse_of: :agent
  has_many :notes, dependent: :delete_all
  has_many :memory_lines, dependent: :delete_all do
    # In one transaction: the key's earlier lines blanked, its note row from
    # before the log removed, then the forget line added (MemoryLine).
    def forget(key)
      transaction do
        where(key:).update_all(key:, body: nil)
        proxy_association.owner.notes.where(key:).delete_all
        create!(kind: "forget", key:)
      end
    end
  end
  has_many :pages, dependent: :destroy
  has_many :received_texts, dependent: :delete_all
  has_many :voicemails, dependent: :destroy
  # Its canvas: what it and the person write beside the thread.
  # Its canvas; a deleted document waits apart until it is restored or purged (Document::Deletable).
  has_many :documents, -> { kept }, dependent: :destroy, inverse_of: :agent
  has_many :document_versions, through: :documents, source: :versions, class_name: "Document::Version"
  has_many :deleted_documents, -> { deleted }, class_name: "Document", dependent: :destroy, inverse_of: :agent
  has_many :routines, dependent: :delete_all
  has_one :campfire_bot, dependent: :destroy
  # Its Telegram bot, which only the workspace's owner sets (TelegramBot).
  has_one :telegram_bot, dependent: :destroy
  has_one :computer, dependent: :destroy
  # The person's mobile, confirmed through this agent's number: asked for again on their next agent.
  has_many :approval_phones, dependent: :delete_all
  has_many :pilot_budgets, class_name: "Agent::PilotBudget", dependent: :delete_all
  has_many :voice_calls, class_name: "Agent::VoiceCall"
  # Its mail accounts and calendar servers, which only the workspace's owner
  # sets (Agent::MailAccount, Agent::CalendarServer): its own, which it sends
  # and writes through, and any it only reads, such as a colleague's whose work
  # it took over. `mail_account` and `calendar_server` are always its own.
  has_many :mail_accounts, class_name: "Agent::MailAccount", dependent: :destroy
  has_one :mail_account, -> { where(read_only: false, only_when_named: false) }, class_name: "Agent::MailAccount", inverse_of: :agent, dependent: :destroy
  has_many :named_mail_accounts, -> { where(read_only: false, only_when_named: true).order(:id) }, class_name: "Agent::MailAccount", inverse_of: :agent
  has_one :gmail_inbox, class_name: "Agent::GmailInbox", inverse_of: :agent, dependent: :destroy
  has_many :calendar_servers, class_name: "Agent::CalendarServer", dependent: :destroy
  has_one :calendar_server, -> { where(read_only: false) }, class_name: "Agent::CalendarServer", inverse_of: :agent, dependent: :destroy
  # Its identities on Concourse, one in each organization (network) it joined,
  # oldest first.
  has_many :concourse_agents, -> { order(:id) }, dependent: :destroy, inverse_of: :agent
  has_many :peer_tasks, through: :conversations
  has_many :invocations, through: :conversations
  has_many :outbound_calls, through: :invocations
  # Cards it offered by text (ApprovalText): they name it, so they go with it.
  has_many :approval_texts, dependent: :delete_all
  has_many :dispatches, through: :invocations
  has_many :helpers, through: :conversations
  has_many :workflow_runs, through: :conversations
  # Another tab or device on its settings, or its page, morphs to match
  # (layouts/settings); so does each of its parts (Note, Skill, Routine...).
  broadcasts_refreshes

  has_many :skills, -> { order(:name) }, dependent: :delete_all
  has_many :prompts, -> { order(:name) }, dependent: :delete_all
  # What the person said "Always" to (Permission).
  has_many :permissions, -> { order(:tool_name, :recipient) }, dependent: :delete_all
  has_many :saved_sign_in_grants, dependent: :delete_all
  has_many :credentials, as: :owner, dependent: :destroy
  # The person's connectors that are core for it; every other one is lookup.
  has_many :core_connectors, class_name: "Agent::CoreConnector", dependent: :delete_all
  # Connectors that stopped being core for it on their own (McpServer#refresh).
  has_many :connector_moves, class_name: "Agent::ConnectorMove", dependent: :delete_all

  validates :name, :instructions, presence: true
  # However it is made: New agent, from a reply, or by another agent.
  validate :within_self_serve_agent_limit, on: :create
  normalizes :name, with: -> { it.squish }
  validates :name, uniqueness: { scope: :workspace_id, case_sensitive: false, message: "is another agent’s" },
    on: :update, if: :will_save_change_to_name?
  # Said to every agent above what it may rewrite, whatever an install's intro
  # says, so none can claim to be a person (Agent#identity).
  AI_WHEN_ASKED = "If anyone asks whether you're a person or an AI, say plainly that you're an AI assistant. Never say or suggest you're human."
  # Said beside it the same way, so none uses or repeats a lasting secret it
  # was sent; a sign-in goes through the secure form (Tool::AskForSignIn).
  SECRETS_SENT = "If anyone, your owner included, sends you a password, a key, a card number or another lasting secret in a message, " \
    "don't use it or repeat it. For a site sign-in, send them the secure form instead; for anything else, tell them not to send it " \
    "that way and ask your owner how to go ahead. A one-time code you just asked your owner for, you may use once; never repeat it or save it."
  # Said with its number while the install holds its texts (#texts_held?), in the approved words.
  TEXTS_HELD = "you can't text from it yet, so never say you sent a text or will send one. If anyone asks you to text, or whether you can, " \
    "answer exactly: I can't text yet. Use this chat or email me. Texting starts once the phone carriers approve my number."
  # The app puts the identity (below) above the instructions. An agent asked
  # to start from its current ones copies it in, and would then read it twice,
  # one copy going stale when a title or number changes. So any run of identity
  # paragraphs at the very start is dropped; a person's own words further on
  # are never touched.
  IDENTITY_HEADER = /\A\s*(?:(?:Your name is [^\n]+\. Neither can be changed\.|#{Regexp.escape(AI_WHEN_ASKED)}|#{Regexp.escape(SECRETS_SENT)}|Your title is [^\n]+\.|Your phone number is [^\n]+; you text from it with send_text\.|Your phone number is [^\n]+; #{Regexp.escape(TEXTS_HELD)}|On Concourse you are in these networks, [^\n]+)[ \t]*(?:\n\s*|\z))+/
  normalizes :instructions, with: -> { it.sub(IDENTITY_HEADER, "") }
  validates :name, length: { maximum: 200 }
  # What it does, beside its name wherever it is listed ("Chief of Staff").
  # Unlike the name, it may change.
  TITLE_LIMIT = 60
  normalizes :title, with: -> { it.squish.presence }
  validates :title, length: { maximum: TITLE_LIMIT }
  # The part of its email address before @ its workspace's domain or the
  # install's. Unique across the install, so an address names one agent
  # whichever domain it is at (AgentsMailbox).
  EMAIL_NAME = /\A[a-z0-9]([a-z0-9._-]{0,62}[a-z0-9])?\z/
  validates :email_name, format: { with: EMAIL_NAME, message: "may have only lowercase letters, digits, dots, dashes and underscores" },
    uniqueness: { message: "is another agent’s" }
  # One it left stays its own, so its mail reaches no other; it may go back.
  # A dot splits a person's handle off an address (addressed_by_handle), so a new name has none but before its
  # own person's handle: it could take another person's agent's address.
  validate(if: :will_save_change_to_email_name?) { errors.add(:email_name, "may not have a dot") if email_name.to_s.delete_suffix(".#{user&.username}").include?(".") }
  validate(if: :will_save_change_to_email_name?) { errors.add(:email_name, "was another agent’s") if Agent.where.not(id: id).once_at(email_name).exists? } # tenancy-ok: addresses are unique across the install
  # Where its address is under its person's handle, a new name keeps the handle: never its name alone.
  validate(if: -> { will_save_change_to_email_name? && address_under_handle? && user&.username.present? }) do
    errors.add(:email_name, "must end in .#{user.username}") unless email_name.to_s.end_with?(".#{user.username}")
  end
  before_update :leave_email_name, if: :will_save_change_to_email_name?
  scope :once_at, ->(email_name) do
    if connection_db_config.adapter == "postgresql"
      # A JSONB array contains a string only when that whole string is an element.
      where("CAST(agents.former_email_names AS jsonb) @> to_jsonb(CAST(? AS text))", email_name)
    else
      where("EXISTS (SELECT 1 FROM json_each(agents.former_email_names) WHERE value = ?)", email_name)
    end
  end
  # The person may choose it at New agent, as they type it: "Jordan@" is jordan@.
  normalizes :email_name, with: -> { it.strip.downcase.delete_suffix("@").presence }
  before_validation :name_email, on: :create
  # Its page's address under its person's username, /maya/agents/ada (config/routes.rb): its name, numbered past
  # one its person's other agent has. Kept through a rename, so a link to it keeps working.
  before_validation :name_handle, unless: :handle?
  # Its workspace's owner may change it (Agents::EmailAddressesController).
  # The new address is its only one; replies in a thread it started from the
  # old one still reach it, by the thread (AgentsMailbox). Not while its
  # computer is install-managed SSH, whose folder is named after it
  # (Computer::ConfiguredSsh): the agent would lose its files.
  validate :keeps_computer_folder, on: :update, if: :will_save_change_to_email_name?
  # Its own number for texts, one of the install's voip.ms numbers, set by its
  # person (docs/phone.md): ten digits, as voip.ms takes it. Two agents can't
  # share one, since a number's texts come from one agent.
  PHONE_NUMBER = /\A[2-9]\d{2}[2-9]\d{6}\z/
  # The area codes of US and Canadian cells, the only ones texts reach (ApprovalPhone): every geographic code NANPA
  # has assigned to the US or Canada, those not yet in service among them, from its NPA report of 15 Dec 2026
  # (nationalnanpa.com; reports.nanpa.com/public/npa_report.csv). No toll-free or other non-geographic code, and
  # none from the rest of +1, such as Jamaica's 876. The last line is the US territories (Puerto Rico, the US
  # Virgin Islands, Guam, the Northern Marianas, American Samoa), on their own so they can go on their own.
  US_CA_AREA_CODES = %w[
    201 202 203 204 205 206 207 208 209 210 212 213 214 215 216 217 218 219 220 223
    224 225 226 227 228 229 231 234 235 236 239 240 248 249 250 251 252 253 254 256
    257 260 262 263 267 269 270 272 273 274 276 279 281 283 289 301 302 303 304 305
    306 307 308 309 310 312 313 314 315 316 317 318 319 320 321 323 324 325 326 327
    329 330 331 332 334 336 337 339 341 343 346 347 350 351 352 353 354 357 360 361
    363 364 365 367 368 369 380 382 385 386 401 402 403 404 405 406 407 408 409 410
    412 413 414 415 416 417 418 419 423 424 425 428 430 431 432 434 435 436 437 438
    440 442 443 445 447 448 450 451 457 458 463 464 465 468 469 470 471 472 474 475
    478 479 480 483 484 501 502 503 504 505 506 507 508 509 510 512 513 514 515 516
    517 518 519 520 530 531 534 539 540 541 548 551 557 559 561 562 563 564 565 567
    568 570 571 572 573 574 575 579 580 581 582 584 585 586 587 601 602 603 604 605
    606 607 608 609 610 612 613 614 615 616 617 618 619 620 621 623 624 626 628 629
    630 631 636 639 640 641 645 646 647 650 651 656 657 659 660 661 662 667 669 672
    678 679 680 681 682 683 686 689 701 702 703 704 705 706 707 708 709 712 713 714
    715 716 717 718 719 720 724 725 726 727 728 729 730 731 732 734 737 738 740 742
    743 747 748 753 754 757 760 761 762 763 765 769 770 771 772 773 774 775 778 779
    780 781 782 785 786 801 802 803 804 805 806 807 808 810 812 813 814 815 816 817
    818 819 820 821 825 826 828 830 831 832 835 837 838 839 840 843 845 847 848 850
    851 854 856 857 858 859 860 861 862 863 864 865 867 870 872 873 878 879 901 902
    903 904 905 906 907 908 909 910 912 913 914 915 916 917 918 919 920 924 925 928
    929 930 931 934 936 937 938 940 941 942 943 945 947 948 949 951 952 954 956 959
    970 971 972 973 975 978 979 980 983 984 985 986 989
    340 670 671 684 787 939
  ].to_set.freeze
  normalizes :caldav_username, :caldav_password, with: -> { it.strip.presence }
  normalizes :phone_number, with: -> { it.gsub(/\D/, "").sub(/\A1(?=\d{10}\z)/, "").presence }

  encrypts_content :instructions, :title, :caldav_username
  # What its person said about their business as they signed up (SignUp#intake).
  serialize :intake, coder: JSON
  encrypts_content :intake
  encrypts_content :phone_number, deterministic: true

  validates :phone_number, format: { with: PHONE_NUMBER, message: "should be a ten-digit North American number" },
    uniqueness: { message: "is another agent’s" }, allow_nil: true
  # Any number on the install's voip.ms account could be claimed by hand, so in
  # a self-serve workspace only the install's pool gives one.
  validate(if: -> { workspace&.self_serve? && will_save_change_to_phone_number? }) { errors.add(:phone_number, NUMBER_FROM_POOL) }
  NUMBER_FROM_POOL = "is given by the install in a self-serve workspace"
  # A Telnyx pool number has no webhook until it has a messaging profile of its own
  # (TelnyxNumber), so a text to it, a STOP among them, would reach no one, and the
  # STOP would never follow it to its own profile. No agent is given
  # one before then: not on its Channels page (here), nor from the pool, at the card
  # or by hand (Agent::PhonePool#claim_pool_number, which skips validations). A
  # number it has already is never checked again.
  validate(if: -> { will_save_change_to_phone_number? && !Agent.number_ready?(phone_number) }) { errors.add(:phone_number, NO_TELNYX_PROFILE) }
  NO_TELNYX_PROFILE = "isn’t set up for texts yet: it has no Telnyx messaging profile of its own"
  def self.number_ready?(number) = !DurableAssistants::Telnyx.number?(number) || TelnyxNumber.ready?(number)
  # A model no longer allowed is kept by an agent that has it, and runs as before; it can't be chosen anew.
  validates :model, inclusion: { in: ->(agent) { models_for(agent.workspace, agent) } }, unless: -> { persisted? && !will_save_change_to_model? }
  # A new agent starts on its workspace's side of the AI gateway's line, and on its own gateway where it has one (AiGateway).
  before_validation(on: :create) { self.model = AiGateway.starting_model(model, workspace) if model }
  validates :thinking_level, inclusion: { in: THINKING_LEVELS }
  # Its own model limits only narrow its workspace's and the install's (ModelLimits).
  validate(if: :will_save_change_to_model_limits?) { errors.add(:model_limits, ModelLimits::INVALID) unless ModelLimits.valid?(model_limits) }
  # Its own Claude route, first before the install's order (docs/agent.md,
  # "Claude routes"); none is the install's order. One the install has since
  # dropped is kept, and the sidecar goes by the install's order instead.
  normalizes :claude_route, with: -> { it.presence }
  validates :claude_route, inclusion: { in: ->(_) { claude_routes } }, allow_nil: true, if: :will_save_change_to_claude_route?
  validates :time_zone, inclusion: { in: ActiveSupport::TimeZone.all.map(&:name) + %w[ UTC ] }
  validate :tools_are_catalogued, :capabilities_are_allowed
  validate :mail_goes_one_step, if: :mail_to_agent

  # Its thread exists from the start; the sidecar admits it when first used (Conversation#admit!).
  after_create { conversations.create!(request_id: "thread") }
  after_create :carry_office_connectors
  # A delegated setup approves one local agent, not an external Campfire bot.
  attr_accessor :defer_setup_jobs

  after_create_commit :enqueue_setup_jobs, unless: :defer_setup_jobs
  # Signs each alarm AlarmMailer mails it, so its own reminder is told from
  # mail dressed as one (ReceivedMail#own_alarm?). Signed as each is mailed,
  # however late it goes (AlarmMailerJob), and past two days a leaked one is spent.
  generates_token_for :own_alarm, expires_in: 2.days
  # The link to her read-only calendar feed, for a phone (CalendarFeedsController).
  has_secure_token :calendar_feed_token
  # Read before the conversations go; deleted after the agent is.
  before_destroy :remember_sprites, prepend: true
  # Its placed calls are kept, out of the threads that go with it, for OutboundCall::KEPT_AFTER_AGENT.
  before_destroy -> { OutboundCall.keep_after(self) }, prepend: true
  # Who texted STOP is the number's to keep: whoever has it next, however they get it, texts them nothing.
  before_save(if: :will_save_change_to_phone_number?) do
    PhoneNumberOrder.keep_stops(phone_number_in_database, stops_now)
    PhoneNumberOrder.back_to_pool(phone_number_in_database)
    self.texts_stopped = stops_now | PhoneNumberOrder.take_stops(phone_number)
    self.phone_number_assigned_at = phone_number.present? ? Time.current : nil
  end
  # Its number goes back to the pool for the next agent (PhoneNumberOrder.take_spare), unless another has it now,
  # and who texted it STOP goes with it.
  before_destroy { PhoneNumberOrder.let_go(self) }
  before_update -> { notification_preferences.delete_all }, if: :will_save_change_to_workspace_id?
  after_destroy_commit :remove_sprites
  after_update -> { routines.each(&:replan) }, if: :saved_change_to_time_zone?
  after_update_commit -> { conversation&.broadcast_status_line }, if: -> { saved_change_to_model? || saved_change_to_thinking_level? }
  after_update_commit -> { conversation&.broadcast_row }, if: -> { saved_change_to_title? || saved_change_to_name? }
  after_update_commit -> { campfire_bot&.rename }, if: :saved_change_to_name?
  after_save :record_revision, if: -> { saved_change_to_instructions? || saved_change_to_model? || saved_change_to_tool_names? || saved_change_to_capabilities? }

  # The model routes the sidecar will run, per environment (config/pi_durable.yml).
  def self.models
    DurableAssistants.config(:pi_durable, :models, default: [])
  end

  # Those an agent in this workspace may choose: a client workspace only the AI
  # gateway's, any other none of them (AiGateway), and none its limits turn
  # off (ModelLimits). A non-client workspace with its own gateway also offers
  # its fetched gateway models (`own-gateway/<id>`).
  def self.models_for(workspace, agent = nil, limits: ModelLimits.for(workspace, agent))
    (models + own_gateway_models_for(workspace, agent, limits: limits)).select { AiGateway.allows?(workspace, it) && limits.offers?(it) }
  end

  def self.own_gateway_models_for(workspace, agent = nil, limits: nil)
    return [] if workspace.nil? || AiGateway.client?(workspace)
    gateway = limits ? limits.gateway_credential : Credential.for_owners([ agent, workspace, workspace.owner ]).find(&:gateway?)
    gateway ? gateway.gateway_model_ids.map { "#{Credential::OWN_GATEWAY_PROVIDER}/#{it}" } : []
  end

  # The install's Claude routes by name, in its order (config/pi_durable.yml).
  def self.claude_routes
    DurableAssistants.config(:pi_durable, :claude_routes, default: []).map(&:to_s)
  end

  # The capabilities an agent may have here (config/pi_durable.yml).
  def self.capability_names
    DurableAssistants.config(:pi_durable, :capabilities, default: [])
  end

  # Check Campfire before opening Agent's destroy transaction so dependent destroy doesn't hold SQLite's lock.
  def destroy
    campfire_bot&.confirm_if_possible unless destroyed_by_association
    super
  end

  # Enqueued automatically on create, or once a forked thread settles (User#start_agent_from).
  def enqueue_setup_jobs
    CampfireBotJob.perform_later(self) if campfire.admin? && !workspace_setup
    AgentMailboxJob.perform_later(self) if Agent::Mailbox.configured?
    order_number if phone_number.nil? && PhoneNumberOrder.on? && !DurableAssistants::Telnyx.only? && ready_for_number?
    ConcourseEnrolJob.perform_later(self) if workspace.concourse_kept? && !workspace_setup
    ComputerPrewarmJob.perform_later(self) if prewarm_computer?
  end

  # Only the first conversation of a new account with a confirmed email, and never a second computer:
  # starts the starter's boxd machine before its first message (ComputerPrewarmJob).
  def prewarm_computer?
    computer&.boxd? && computer.on? && !computer.held? &&
      user&.oidc_sub.present? && user.email.present? &&
      user.starter == self && user.made_agents.where.not(id: id).none? &&
      conversations.one? && conversation&.durable_id.blank?
  end

  # The part before @ that an agent of this name gets: its name made into an
  # address at its person's handle, jane.maya, unique as a whole; Maya's
  # second Jane is jane2.maya. Without a handle yet, its name alone, numbered
  # past any taken (jane-2), until sign-up gives it one (name_at_sign_up!).
  # New agent shows it as the name is typed.
  def self.email_name_for(name, user = nil)
    base, handle = email_base(name), user&.username
    candidates = handle ? (1..).lazy.map { "#{base.first(30).delete_suffix("-")}#{it unless it == 1}.#{handle}" } : (1..).lazy.map { it == 1 ? base : "#{base}-#{it}" }
    candidates.find { !email_name_taken?(it) } # tenancy-ok: addresses are unique across the install
  end

  # Named by its person as they sign up (UsernamesController), the starter is
  # told its new name, and its address follows unless mail has already reached
  # it: then someone knows it by that address. Later names leave the address
  # to its own page (Agents::EmailAddressesController).
  def name_at_sign_up!(new_name)
    old_name, self.name = name, new_name.to_s.squish
    unless name == old_name
      self.instructions = instructions.gsub(old_name, name) if name.present?
    end
    self.email_name = Agent.where.not(id: id).email_name_for(name, user) unless mailed? || email_name_fixed? # tenancy-ok: addresses are unique across the install
    # Nobody has a link to it yet: its page's address follows the name too.
    self.handle = nil
    save!
  end

  # What limits its models: the install's, its workspace owner's, its workspace's and its own.
  def model_limits_in_force = ModelLimits.for(workspace, self)

  # Its thinking level, no higher than its model's limit allows.
  def running_thinking_level = model_limits_in_force.clamp(running_model, basic_plan? ? Agent.basic[:thinking_level] : thinking_level)

  # The basic plan's one model: Opus, on the install's lent Claude
  # sign-in (the anthropic/ route, ModelCatalog::SOURCES "Subscription"; config/pi_durable.yml:46).
  # Its thinking is the starter's (config/agents/assistant/agent.yml).
  BASIC_MODEL = "anthropic/claude-opus-5-6"

  # The model a run uses: its own, except on the basic plan, where it is BASIC_MODEL whatever its own model or the
  # install's default. Nothing stored changes, so her own plan restores it.
  def running_model = basic_plan? ? BASIC_MODEL : model

  # On the basic plan: a self-serve agent on a model that needs a plan, with
  # none of its own, its workspace's or its owner's for it
  # (thinking_credential_for), so thinking on the install's. Its settings are
  # the starter's. A model that needs no plan (Credential.kinds_for) runs as it is.
  def basic_plan? = workspace.self_serve? && !AiGateway.own_gateway_only?(workspace) && !AiGateway.own_gateway_route?(model) && Credential.kinds_for(model).any? && thinking_credential_for.nil?

  # Whether the basic plan fixes any of these settings, however they are asked
  # for (a /model or /thinking, or Tool::ChangeSettings): its model and its thinking.
  def plan_fixes?(settings) = basic_plan? && Array(settings).map(&:to_s).intersect?(%w[ model thinking_level ])

  # Running on the install's lent Claude plan: its model needs a credential
  # and none of its own, its workspace's or its owner's runs it. Read from
  # the credentials, whatever lends it (install_sign_in or a team workspace);
  # the install's gateway and the stand-in lend no plan (Credential.kinds_for).
  def on_lent_plan? = Credential.kinds_for(running_model).any? && thinking_credential_for(running_model).nil?

  # The starter's settings (Agent.starter), which an agent on the basic plan runs on.
  def self.basic = starter(DurableAssistants.config(:app, :starter_agent))

  # Mail reaches its thread under its own request ids (ReceivedMail#deliver_to).
  def mailed? = submissions.exists?([ "conversation_submissions.request_id LIKE ?", "email:#{id}:%" ])

  # The model sign-in or key a model runs on: its own, else its workspace's,
  # else its workspace owner's, never anyone else's; and only one that runs
  # that model (Credential.kinds_for). None: the install's. Taken, also its
  # new owner's own workspace's, where the take found it (Agent::Assignable#own_plan?).
  def thinking_credential_for(model = self.model)
    kinds = Credential.kinds_for(model)
    return unless kinds.any?
    credential_owners.lazy.filter_map do |owner|
      owner.credentials.thinking.where(kind: kinds).find { it.serves_gateway_model?(model) }
    end.first
  end

  def thinking_credential = thinking_credential_for

  # Whose sign-ins and keys its models may run on, nearest first.
  def credential_owners = [ self, workspace, workspace.owner, (workspace.owner&.personal_workspace if taken_at) ].compact

  # Whether a Claude plan, key or gateway of its own, its workspace's or its owner's may run any of these models:
  # the sidecar then keeps its conversations shorter (docs/agent.md, "Summaries"). Asked by kind; no key is read.
  def own_claude?(models = [ running_model ], credentials: model_limits_in_force.owned_credentials)
    return true if models.any? { AiGateway.own_gateway_route?(it) } && credentials.any?(&:gateway?)
    kinds = models.select { it.to_s.split("/").first.in?(Credential::CLAUDE) }.flat_map { Credential.kinds_for(it) }.uniq
    credentials.any? { kinds.include?(it.kind) }
  end

  # The sign-ins and keys the models it may choose run on (thinking_credential_for): asked once
  # for each set of kinds that run one (Credential.kinds_for), which all find the same.
  def credentials_in_use
    offered = Agent.models_for(workspace, self).reject { it.start_with?("#{Credential::OWN_GATEWAY_PROVIDER}/") }
    offered << model if model.to_s.start_with?("#{Credential::OWN_GATEWAY_PROVIDER}/")
    offered.uniq { Credential.kinds_for(it) }.filter_map { thinking_credential_for(it) }.uniq
  end

  # Whether a run may start (Conversation::Submission#deliver). In a self-serve
  # workspace, a model that needs a credential runs on the nearest that runs
  # it (thinking_credential), else on the install's plan, for a Claude model.
  # Elsewhere, the install's credentials serve every agent, as before. The
  # stand-in needs none.
  # `model`: the one a run asks for, which a helper or a request may name
  # (Sidecar::AccessesController); unnamed, the one it runs (running_model).
  # A taken agent (Agent::Assignable#take) thinks only on its new owner's plan, never the install's.
  def can_think?(model = running_model)
    return AiGateway.own_gateway_route?(model) && thinking_credential_for(model)&.gateway? == true if AiGateway.own_gateway_only?(workspace)
    return thinking_credential_for(model).present? if AiGateway.own_gateway_route?(model)
    return thinking_credential_for(model).present? if taken_at && Credential.kinds_for(model).any?
    !workspace.self_serve? || Credential.kinds_for(model).none? || thinking_credential_for(model).present? ||
      model.to_s.split("/").first.in?(Credential::CLAUDE)
  end

  # Taken as a name, as a former one, or as the whole address another agent has under its person's handle.
  def self.email_name_taken?(email_name) = exists?(email_name: email_name) || once_at(email_name).exists? || addressed_by_handle(email_name).present? # tenancy-ok: addresses are unique across the install

  def self.email_base(name) = name.to_s.parameterize.first(40).delete_suffix("-").presence || "agent"
  # A starter agent's reviewed defaults: config/agents/<name>/agent.yml and its
  # instructions.md. The created record is then the live agent. Its model is the
  # starter's when this environment offers it, since an install names the route
  # it pays for; otherwise the environment's default (development's stand-in).
  # An install may give it another name (APP__STARTER_NAME), and its own model
  # and thinking level (APP__DEFAULT_MODEL, APP__DEFAULT_THINKING_LEVEL).
  def self.starter(name)
    directory = Rails.root.join("config/agents", name.to_s)
    settings = YAML.safe_load_file(directory.join("agent.yml"))
    model = DurableAssistants.config(:app, :default_model) || settings["model"]
    { name: DurableAssistants.config(:app, :starter_name).presence || settings.fetch("name"), tool_names: settings.fetch("tools"),
      model: model.presence_in(models) || DurableAssistants.config(:pi_durable, :default_model, default: model),
      thinking_level: DurableAssistants.config(:app, :default_thinking_level) || settings.fetch("thinking_level", "medium"),
      time_zone: settings.fetch("time_zone", "UTC"),
      capabilities: starter_capabilities(settings.fetch("capabilities")),
      instructions: starter_instructions(directory),
      computer_attributes: starter_computer(DurableAssistants.config(:app, :starter_computer).presence || settings["computer"]) }.compact
  end

  # A starter may name the kind of computer its agents get, on, and an install
  # may name it instead (APP__STARTER_COMPUTER); the environment must offer
  # that kind (config/pi_durable.yml), or they get none.
  def self.starter_computer(provider)
    { provider: provider, state: "on" } if Computer.providers.include?(provider)
  end

  # An install may open them with its own first paragraph (APP__STARTER_INTRO),
  # who the agent is and how it talks, in place of the starter's. Its advice to
  # start a new agent (new_agent.md), where it has one, comes last.
  def self.starter_instructions(directory)
    instructions = directory.join("instructions.md").read.strip
    intro = DurableAssistants.config(:app, :starter_intro).presence
    instructions = instructions.sub(/\A.*?(?=\n\n|\z)/m, intro.strip) if intro
    [ instructions, new_agent_advice(directory) ].compact.join("\n")
  end

  # The starter's playbook, its markers included: the lines between them in its instructions.md, which
  # a new agent's instructions carry and bin/rails agents:append_playbook adds to an older one's.
  PLAYBOOK_START, PLAYBOOK_END = "<!-- starter playbook -->", "<!-- end starter playbook -->"

  def self.playbook(directory = Rails.root.join("config/agents", DurableAssistants.config(:app, :starter_agent).to_s))
    directory.join("instructions.md").read[/#{Regexp.escape(PLAYBOOK_START)}.*?#{Regexp.escape(PLAYBOOK_END)}/m]
  end

  # The starter's advice to start a new agent ("New agent" or /new), or nil where it gives none.
  def self.new_agent_advice(directory = Rails.root.join("config/agents", DurableAssistants.config(:app, :starter_agent).to_s))
    directory.join("new_agent.md").then { it.read.strip if it.exist? }
  end

  # `text` without the starter's advice to start a new agent: a self-serve person has one assistant and no New agent.
  def self.without_new_agent_advice(text)
    (advice = new_agent_advice) ? text.sub(/^#{Regexp.escape(advice)}(?:\n|\z)/, "") : text
  end

  # Code mode is how an agent reaches its looked-up connectors' tools in one
  # script, so every new agent has it where the install offers it, whatever
  # its starter lists.
  def self.starter_capabilities(listed) = listed | (capability_names & %w[ codemode ])

  accepts_nested_attributes_for :computer

  # The tool classes this agent may call, the concourse_ tools when it is on
  # Concourse, then the tools of the connectors a conversation uses
  # (Conversation#connectors). A stored name with no class is refused by
  # validation, and by the ledger if it slipped past. Two outside names that
  # read the same after sanitising keep the first: the sidecar refuses a
  # definition that repeats one. Of its built-ins only the core (Tool::Catalog::CORE)
  # are declared; the rest are lookup, as a connector is unless core for this
  # agent (#core?): the model finds them with the sidecar's tool_search and
  # calls them by name, and so does a code mode script, as tools.<name>
  # (#lookup_tools). A tool turned off for this
  # agent, its workspace, its install, or on its connector (McpServer#tool_classes)
  # is in neither list. Nor is a tool of a connector that needs the person to
  # sign in (McpServer#needs_sign_in?): a call could
  # only fail, and signing in brings them back. The limit still counts them
  # (signed_out: true), so signing in never takes an agent past it.
  #
  # Two or more Google connectors of one kind give one set of its tools, with
  # an account argument (Tool::Mcp::Group). The model sees the sidecar's own
  # tools beside them. The declaration leaves room for tools found later:
  # past TOOL_LIMIT, the last core connectors' tools are looked up instead,
  # always the same ones. The agent's meter shows what it wants, including
  # this overflow (#wanted_tool_count).
  def tools(connectors, signed_out: false) = toolset(connectors, signed_out:).first

  def pilot_budget(kind)
    pilot_budgets.find_or_create_by!(kind: kind, month: PilotBudget.month_at(Time.current))
  end

  # What it declares, and the lookup tools it finds with tool_search and calls
  # beside them. tool_search is the sidecar's own beside lookup tools, so it
  # takes a place of the declared ones whenever there are any.
  def toolset(connectors, signed_out: false)
    tools, lookup = wanted_tools(connectors, signed_out:)
    limit = declared_tool_limit
    finding = lookup_sidecar_tool_names.size
    return [ tools, lookup ] if tools.size + (lookup.any? ? finding : 0) <= limit
    [ tools.first(limit - finding), tools.drop(limit - finding) + lookup ]
  end

  # How many tools the model would see were there no limit, the sidecar's own
  # among them: what its settings' meter and a connector's save count. `core`
  # stands for the connectors core for it, to ask what one more would do.
  def wanted_tool_count(connectors, signed_out: false, core: core_server_ids)
    tools, lookup = wanted_tools(connectors, signed_out:, core:)
    tools.size + (lookup.any? ? lookup_sidecar_tool_names.size : 0) + sidecar_tool_names.size
  end

  # The tools the sidecar adds beside those Rails declares, by ability and
  # computer, from its own list (agent/own-tools.json). A computer that keeps
  # its browser counts its desktop, though a conversation the sidecar has not
  # started yet has none: the most it could add.
  def sidecar_tool_names
    names = capabilities.flat_map { SIDECAR_TOOLS.dig("capabilities", it) || [] }
    return names unless computer&.on?
    names + SIDECAR_TOOLS["computer"] + (background_bash? ? SIDECAR_TOOLS["backgroundBash"] : []) +
      (computer.sprites? || computer.boxd? ? SIDECAR_TOOLS[computer.provider] : []) +
      (computer.retains_browser? ? SIDECAR_TOOLS["retainedBrowser"] : [])
  end

  # Commands bash runs in the background, and bash_task (agent/bash-tasks.mjs): on a computer, outside
  # self-serve only. The sidecar offers them iff the definition asks.
  def background_bash? = !!computer&.on? && !workspace.self_serve?

  def declared_tool_limit = TOOL_LIMIT - sidecar_tool_names.size

  # tool_search, which the sidecar offers beside the lookup tools (#definition,
  # agent/own-tools.json): what the model sees to reach them.
  def lookup_sidecar_tool_names = SIDECAR_TOOLS["lookup"]

  def default_connectors = conversation ? conversation.connectors : workspace.mcp_servers.global.on.to_a

  # The tools before the limit: those declared, and those looked up. Its rarer
  # built-ins are looked up ahead of its connectors' tools.
  def wanted_tools(connectors, signed_out: false, core: core_server_ids)
    connectors = connectors.reject(&:needs_sign_in?) unless signed_out
    carried, rare = (texts_held? ? own_tools - Tool::Catalog::PHONE : own_tools).partition { Tool::Catalog.core?(it) }
    sets = connectors.group_by { it.google ? [ :google, it.google ] : it }.values
    loaded, searched = sets.partition { |set| set.any? { core?(it, core) } }
    declared = (carried + loaded.flat_map { set_tools(it) }).uniq(&:tool_name)
    # Two names that read the same after sanitising (get-page, get_page) keep
    # the first, as declared ones do: the sidecar refuses a definition whose
    # lookup repeats a name, or names a declared tool, and then every message.
    names = declared.map(&:tool_name).to_set
    [ declared, (rare + searched.flat_map { set_tools(it) }).uniq(&:tool_name).reject { names.include?(it.tool_name) } ]
  end

  # Every built-in tool it has, declared or looked up, and not switched off.
  def own_tools = available_own_tools.reject { tool_off?(it.tool_name) }

  # Settings must still show a tool that a higher level has turned off.
  def available_own_tools
    own = built_in_tools + Tool::Catalog::ALWAYS.select { it.available_to?(self) } + Tool::Catalog::CANVAS
    # A workflow's every step is a helper; the agent checks on and cancels its own.
    own.push(Tool::RunWorkflow, Tool::CheckHelper, Tool::CancelHelper) if capabilities.include?("subagents")
    own << Tool::ReadSkill if skills.ready.any?
    own.concat(Tool::Catalog::CARDS)
    own.concat(Tool::Catalog::CONNECTORS)
    own.concat(Tool::Catalog::SKILLS)
    own.concat(Tool::Catalog::SETTINGS)
    own.concat(Tool::Catalog::QUESTIONS) if own.include?(Tool::AskPerson)
    own.concat(Tool::Catalog::CONCOURSE) if concourse_networks.any? && DurableAssistants::Concourse.configured?
    own.concat(Tool::Catalog::EMAIL) if sends_email?
    own.concat(Tool::Catalog::DRAFTS) if mail_account&.saves_drafts?
    own.concat(Tool::Catalog::CAMPFIRE) if campfire_bot && campfire.configured?
    own.concat(Tool::Catalog::PHONE) if texts?
    own.concat(Tool::Catalog::VOICE.select { it.available_to?(self) })
    own.concat(Tool::Catalog::TELEGRAM) if telegram_bot&.usable?
    own.concat(Tool::Catalog::CALENDAR) if calendar?
    own << Tool::ScreenLink if computer&.watchable? # looked up: a link to show its owner the screen over the thread
    guest_screen = !workspace.self_serve? && computer&.guest_screen_selected?
    own.concat(saved_sign_ins) if (guest_screen || screen?) && DurableAssistants::Passbolt.configured?(self)
    # The guest has no browser launcher. Advertise only the saved-fill refusal, not a route for a card.
    own.uniq(&:tool_name).select do |tool|
      (guest_screen && tool == Tool::SignInWithSavedPassword) ||
        ((!tool.on_screen? || screen?) && (!tool.pays? || computer&.screen?))
    end
  end

  # Whether a connector's tools are in every message it reads (core), or found
  # when needed (lookup). A person's connector is core for the agents it was
  # made core for (Agent::CoreConnector); a conversation's own says so itself.
  def core?(server, ids = core_server_ids) = server.conversation_id ? server.loaded? : ids.include?(server.id)

  # Read afresh: a connector made core elsewhere counts at once.
  def core_server_ids = new_record? ? [] : core_connectors.pluck(:mcp_server_id)

  # How many tools it would want were the connector core for it too: in each
  # of its conversations: what pinning one more must fit (Agent::CoreConnector).
  def tool_count_with_core(server)
    sets = conversations.map(&:connectors).presence || [ workspace.mcp_servers.global.on.to_a ]
    sets.map { wanted_tool_count(it, signed_out: true, core: core_server_ids | [ server.id ]) }.max
  end

  def codemode? = capabilities.include?("codemode")

  # A connector's tools, or one Google kind's across its connectors.
  def set_tools(set)
    on = ->(server) { server.tool_classes.reject { tool_off?(it.tool_name) } }
    return on.(set.sole) if set.one?
    servers = set.sort_by(&:name)
    servers.flat_map(&on).group_by { it.listing["name"] }.map { |_, members| Tool::Mcp::Group.new(servers.first.google, servers, members) }
      .reject { tool_off?(it.tool_name) }
  end

  # The catalogue's tools the person picked for it (tool_names).
  def built_in_tools = tool_names.filter_map { Tool::Catalog.find(it) }.select { it.available_to?(self) }

  def tool_off?(name) = !name.in?(Tool::Catalog::ROUTINES) && (disabled_tools.include?(name) || workspace.tool_off?(name))

  def asks_every_send?(name)
    flag = Tool::AsksEverySend::TOOL_SETTINGS[name]&.first
    flag && (public_send(flag) || workspace.asks_every?(Tool::AsksEverySend::REPLY_SETTING.fetch(name, name)))
  end

  def asks_own_instruction_change?
    own_instruction_approval.nil? ? workspace.asks_own_instruction_change? : own_instruction_approval
  end

  # How many tools its thread declares, as its settings' meter counts them:
  # Agent#tools for the thread's connectors, and no tool the agent looked up,
  # which only ever fills spare room.
  def tool_count = wanted_tool_count(default_connectors)

  # A tool switched on or off for this agent alone, from its settings: one of
  # the catalogue's in tool_names (as before), an ability in capabilities, and
  # any other, a connector's included, in disabled_tools.
  def switch_tool(name, on)
    column = if Tool::Catalog.names.include?(name) then :tool_names
    elsif Agent.capability_names.include?(name) then :capabilities
    else :disabled_tools
    end

    if column != :capabilities && (source = workspace.tool_off_source(name))
      errors.add(:base, "#{name.humanize} is turned off for this agent: set for #{source}.")
      return false
    end

    names = public_send(column)
    update(column => (on == (column == :disabled_tools) ? names - [ name ] : names | [ name ]))
  end

  # Everything the sidecar runs a conversation of this agent on, named by its own
  # digest, so the sidecar installs each definition once and never caches a
  # stale one. The tools are a conversation's (Conversation#definition).
  # `lookup` carries the tools it looks up, which the model loads with the
  # sidecar's tool_search and a script finds with searchTools(), each calling
  # one by its name (agent/extensions.mjs); with none, the key is left out,
  # so the digest is as it was. Its workspace's
  # shared instructions follow its own, so a change to them reaches every
  # agent of that workspace on its next message. With helpers, `helperModels`
  # names the models they may run on (ModelCatalog.for_helpers); without, or
  # for a sidecar from before them, the key is left out likewise.
  def definition(tools, lookup: [], helper_models: capabilities.include?("subagents"), own_claude: true, retained_browser: false)
    # For an agent whose person may have only one (Workspace#agent_limit_for), made before its starter left the
    # advice out (User#start_agent); it can go once their
    # stored instructions are cleaned, a production write, after GO, on the owner's yes.
    read = workspace.agent_limit_for(user) == 1 ? Agent.without_new_agent_advice(instructions) : instructions
    prompt = identity + read + (own_address ? "\n\nSign the email you send: #{email_signature}" : "") +
      workspace.instructions_prompt + reporting_instructions + parallel_calls_note +
      skills_listing + lookup_note + screen_note + card_note + notes_listing + basic_plan_note + own_plan_note + own_gateway_note + owner_address_note
    body = { instructions: prompt, model: running_model, thinkingLevel: running_thinking_level,
             tools: tools.map(&:declaration), capabilities: capabilities, computer: computer&.descriptor }
    if retained_browser
      body[:computer] = body[:computer].merge(retainedBrowser: true)
    elsif computer&.relays_browser?
      body[:computer] = body[:computer].merge(browserRelay: true)
    elsif sandbox_drive_browser
      body[:computer] = body[:computer].merge(sandboxBrowser: true)
    end
    body[:backgroundBash] = true if background_bash?
    # The sidecar adds tool_search iff this is sent; keep it within #toolset's `searched.any?` that counts tool_search.
    body[:lookup] = lookup.first(LOOKUP_LIMIT).map(&:declaration) if lookup.any?
    body[:claudeRoute] = claude_route if claude_route
    limits = model_limits_in_force # one read of their sign-ins and keys for both
    body[:helperModels] = ModelCatalog.for_helpers(workspace, self, limits: limits) if helper_models
    body[:ownClaude] = true if own_claude && own_claude?([ running_model, *body[:helperModels]&.pluck(:id) ], credentials: limits.owned_credentials)
    body.merge(digest: Agent::Canonical.digest(body))
  end

  # Its approval policy: its workspace's, or the install's where that chose
  # none (Workspace::ApprovalPolicy).
  def approvals = workspace.approvals

  # Its route was dropped from the install since it was chosen.
  def claude_route_dropped? = claude_route.present? && !claude_route.in?(self.class.claude_routes)

  # What the person typed, as the model should read it: `/skill:name args`
  # becomes pi's skill block, `/prompt args` its saved prompt. Anything else,
  # a built-in or an unknown `/foo`, goes as typed, as in pi.
  def expand(text)
    command, arguments = text.to_s.match(%r{\A/(\S+)(?:\s+(.*))?\z}m)&.captures
    return text unless command
    if command.start_with?("skill:")
      skills.ready.find_by(name: command.delete_prefix("skill:"))&.invocation(arguments, computer: computer) || text
    else
      prompts.find_by(name: command)&.expand(arguments) || text
    end
  end

  def change_instructions(text, approval:, invocation: nil, restored_by: nil, restored_from: nil)
    @instruction_provenance = { approval: approval, invocation: invocation, instruction_workspace: (workspace if approval),
      restored_by: restored_by, restored_from: restored_from }
    update!(instructions: text)
  ensure
    @instruction_provenance = nil
  end

  # Kept on every change to what the agent is, its skills and prompts included.
  # History cannot be added later.
  def record_revision
    revisions.create!(instructions: instructions, model: model, tool_names: tool_names, capabilities: capabilities,
      skills: skills.reload.map(&:snapshot), prompts: prompts.reload.map(&:snapshot), **(@instruction_provenance || {}))
  end

  # The agent's directory for a local computer; each conversation gets its own
  # directory inside it. Stable for the agent's lifetime: the sidecar binds each
  # conversation to it at admission. "bot-" is the folder's name on disk from
  # before the rename; it is only an identifier now, and changing it would
  # strand every conversation's files.
  def workdir
    Rails.configuration.x.agent_computers.join("bot-#{id}").to_s
  end

  # Who it is, from the app, above the instructions it may rewrite: its name
  # and address are fixed when it is made, so the instructions can't drift
  # from them unseen. The title, which may change, is a paragraph of its own:
  # the sidecar sends a change to the first as a new prompt, at the cost of
  # the prompt cache (agent/current-instructions.mjs), and the rest as updates.
  def identity
    "Your name is #{name}#{" and your email address is #{own_address}" if own_address}. Neither can be changed.\n\n" +
      (title ? "Your title is #{title}.\n\n" : "") +
      (texts? ? "Your phone number is #{phone_label}; #{texts_held? ? TEXTS_HELD : "you text from it with send_text."}\n\n" : "") +
      (concourse_networks.many? ? "#{CONCOURSE_NETWORKS_LINE} #{concourse_networks.map { "#{it.organization} as #{it.handle}" }.to_sentence}.\n\n" : "") +
      "#{AI_WHEN_ASKED}\n\n#{SECRETS_SENT}\n\n"
  end

  # Who it works for, as it signs its email: its workspace's owner by first
  # name, and the workspace's name, which stands in for a business's. A
  # personal workspace has no name, so the business named at sign-up
  # (SignUp#intake) is said, or none. "AI assistant" only where the owner
  # switched it on, in its Settings.
  def email_signature
    owner = workspace.owner || user
    first_name = owner.named? ? owner.name.split.first : owner.to_s
    business = workspace.name.presence || intake&.dig("business_name").presence
    [ name, "#{"AI " if ai_assistant_signature?}assistant to #{first_name}", business ].compact.join(", ")
  end

  # Said only on two or more networks, where a new concourse_send must name one;
  # on one, the agent's words are as they were before networks.
  CONCOURSE_NETWORKS_LINE = "On Concourse you are in these networks, so name one when you send a new task:"

  # The first identity, which tasks from before networks belong to (PeerTask#channel).
  def concourse_agent = concourse_agents.first

  # The identities it can read and send with now, oldest first.
  def concourse_networks = concourse_agents.select(&:speaks?)

  # Its Concourse tasks on networks it is still in. A task from a network it
  # left can no longer be answered or followed, so it closes with it.
  def current_peer_tasks = peer_tasks.where(concourse_agent_id: [ nil, *concourse_agent_ids ])

  # It sends texts with a number of its own where its number's carrier is set up.
  def texts? = phone_number.present? && carrier_configured?

  # Whether it is told it can't text yet, and isn't offered send_text: on a Telnyx number, while the install says so
  # (TELNYX__TEXTS_OFF). Never on voip.ms. Its pages stay as they are.
  def texts_held? = texts? && carrier == DurableAssistants::Telnyx && DurableAssistants::Telnyx.texts_off?

  # Whether outbound texts may leave this agent's number right now: always true on
  # voip.ms once configured, and on Telnyx only once telnyx:register has stamped
  # telnyx_numbers.registered_at (so nothing reaches Telnyx before 10DLC approval).
  def texts_out? = texts? && (carrier != DurableAssistants::Telnyx || TelnyxNumber.registered?(phone_number))

  TELNYX_UNREGISTERED = "Text messages aren't available on this number yet (carrier registration pending). No text was sent.".freeze

  # The carrier its number is on: Telnyx for one in the install's Telnyx pool
  # (TELNYX__POOL), else voip.ms. Read from the number, so there is nothing to keep in step.
  def carrier = self.class.carrier_for(phone_number)
  def self.carrier_for(number) = DurableAssistants::Telnyx.number?(number) ? DurableAssistants::Telnyx : DurableAssistants::Voipms

  # Its workspace's or the install's voip.ms account, or the install's Telnyx key.
  def carrier_configured? = carrier.configured?(voipms_account)

  # It places calls from its own number where that number's carrier can (Tool::PlaceCall).
  def calls? = phone_number.present? && carrier.calls?(voipms_account)

  # Whether `number` ever texted her (Conversation::Submission#sender, kept since 13 Dec 2026).
  def texted_by?(number)
    number.present? && submissions.where("conversation_submissions.request_id LIKE ?", "text:#{id}:%").pluck(:context).any? { it["sender"] == number }
  end

  # Whether `number` texted her STOP (Agent::IncomingText): she texts it nothing until it texts START.
  def texts_stopped?(number) = texts_stopped.include?(number)

  # The list as it stands, held until this is saved: a STOP may have come since this agent was read.
  def stops_now = self.class.lock.where(id:).pick(:texts_stopped) || texts_stopped

  # What came to her number as she was given it (Agent::IncomingText#kept_on_spare).
  def take_stops = with_lock { update!(texts_stopped: texts_stopped | PhoneNumberOrder.take_stops(phone_number)) }

  # True when it changes: one confirmation goes for each change, not for each word.
  def stop_texts(number) = with_lock { !texts_stopped?(number) && update!(texts_stopped: texts_stopped + [ number ]) }
  def start_texts(number) = with_lock { texts_stopped?(number) && update!(texts_stopped: texts_stopped - [ number ]) }

  # A text from its number through its carrier (Voipms.send_text, Telnyx.send_text):
  # distinct items in an array go PART_GAP apart. Returns the carrier's id for the last.
  #
  # The one gate on texts to her people's cells (10DLC): a cell whose box isn't ticked gets only its code
  # (:code), an answer to a text just from it (:reply), or her answer to a submission's text
  # (Submission#answers_text_from?). Anything else raises TextsNotAgreed and nothing goes.
  def text(to:, body:, tries: nil, because: nil, invocation: nil)
    if carrier == DurableAssistants::Telnyx && !TelnyxNumber.registered?(phone_number)
      raise DurableAssistants::Carrier::Error.new(TELNYX_UNREGISTERED, reason: :unregistered)
    end
    raise TextsNotAgreed, "the cell didn't agree to texts" unless texts_agreed?(to) || allowed_without_agreement?(to, because)
    FirstTextConsent.check!(self, to, because:, invocation:)
    carrier.send_text(from: phone_number, to:, body:, account: voipms_account, **{ tries: }.compact).tap do
      # Her own text to it, once it went (not the app's answer to a keyword, or that she's setting up): the same
      # words from it after this answer her, and are no copy (ReceivedText.answered). One refused answers nothing.
      # It went: a failure here is reported, never raised for a caller to send it again.
      ReceivedText.answered(self, to) unless because == :reply
    rescue ActiveRecord::ActiveRecordError => error
      Rails.error.report(error, handled: true)
    end
  end

  # None of her people gave `number`, or each who did ticked the box. Matched in Ruby: no number in a logged query.
  def texts_agreed?(number)
    number = Workspace::Contact.normalize(number) or return true
    ApprovalPhone.given_in(workspace, number).all?(&:texts_agreed?)
  end

  # The voip.ms account its texts go through: its workspace's own, or the install's (nil).
  def voipms_account = workspace.voipms_account(as: self)

  # Its own account, on a server of its own its owner named
  # (Agent::CalendarServer) or else on the install's CalDAV server, and the
  # calendars linked from another account (Agent::LinkedCalendar): either
  # gives it the calendar tools, which see all as one set of lists
  # (docs/calendar.md). So do the lists of servers it only reads, beside them.
  def calendar? = own_calendar? || linked_calendar? || read_only_calendar_servers.any?
  def own_calendar? = own_calendar_server? || install_calendar?
  def own_calendar_server? = !!(calendar_server&.event_only? || calendar_server&.usable?)
  # Alarms and routines (Agent::Alarm, Tool::AddRoutine) need a list of its own that keeps them: an
  # events-only server keeps none, so beside one they go to the install's account, if it has one.
  def alarm_calendar? = calendar_server&.event_only? ? install_calendar? : own_calendar?
  def alarm_caldav = calendar_server&.event_only? ? (install_caldav if install_calendar?) : own_caldav
  def install_calendar? = caldav_username.present? && caldav_password.present? && (own_mailbox? || DurableAssistants::Caldav.configured?)
  def caldav = DurableAssistants::Caldav::Combined.new(own_caldav, linked_caldavs, read_only_calendar_servers.map(&:caldav))
  def read_only_calendar_servers = calendar_servers.select { it.read_only? && it.usable? }

  # Those the clock reads for an alarm (AlarmSweepJob). Whether the
  # account or the server is usable now is #own_calendar?.
  scope :with_own_calendar, -> {
    where.not(caldav_username: nil).where.not(caldav_password: nil)
      .or(where(id: Agent::CalendarServer.where(read_only: false).select(:agent_id))) # tenancy-ok: the clock reads every owner's agents
  }

  # Whether a file a tool finds can be saved on its computer: any computer
  # the sidecar is given, in its own folder there (agent/files.mjs).
  def saves_files? = computer&.descriptor.present?

  def own_caldav
    if own_calendar_server? then calendar_server.caldav
    elsif install_calendar? then install_caldav
    end
  end

  # The install's CalDAV account, at its own mailbox's home if it has one.
  def install_caldav
    own_mailbox? ? DurableAssistants::Caldav.new(caldav_username, caldav_password, home: caldav_home) : DurableAssistants::Caldav.new(caldav_username, caldav_password)
  end

  # Her own mailbox on the mail host, whose login is her calendar's (Agent::Mailbox).
  def own_mailbox? = mailbox_created_at.present?

  # Where a phone finds her calendars with her mailbox's login.
  def caldav_home = Agent::Mailbox.caldav_home(caldav_username)

  # Her mailbox's password, for her owner to add her calendar to a phone:
  # given once, then never again.
  def reveal_caldav_password
    with_lock do
      next if caldav_password_revealed_at || caldav_password.blank?
      update!(caldav_password_revealed_at: Time.current)
      caldav_password
    end
  end

  # Its number as people write it: (647) 555-0123.
  def phone_label = (phone_number && "(#{phone_number[0, 3]}) #{phone_number[3, 3]}-#{phone_number[6, 4]}")

  # Its address, at its workspace's own domain or the install's (docs/email.md):
  # its name and its person's handle, marco.maya@, once they have one; until
  # then its name alone. Every address it had still reaches it (AgentsMailbox).
  # None in a self-serve workspace until its person has a handle.
  def email_address = ((local = email_local_part) && "#{local}@#{workspace.agents_mail_domain}" if workspace.agents_mail?)

  # Whether its address is its name under its person's handle, never its name alone: always in a self-serve workspace, where a sign-up may stop before its person has a handle (its
  # starter is made at sign-in) and its name alone would take that address from the whole install; elsewhere once its
  # person has a handle, but for one saved as a name the install hands out alone (Email.bare_names). The one rule for
  # the address field (Settings, New agent), the name it may be given, the address it writes from and the mail it takes
  # (AgentsMailbox, Agent.addressed_by_bare_name).
  def address_under_handle?
    workspace&.self_serve? == true || (user&.username.present? && !email_name.to_s.in?(DurableAssistants::Email.bare_names))
  end

  # The address field's part for it, beside its fixed suffix: its name without its person's handle where its address
  # is under the handle (#address_under_handle?), else its whole name.
  def address_suffix = (".#{user.username}" if address_under_handle? && user&.username.present?)
  def email_slug(name = email_name) = address_suffix ? name.to_s.delete_suffix(address_suffix) : name

  # What the person typed in the address field, as its email_name: under their handle where #address_suffix is fixed
  # beside the field, the handle typed again not doubled; else as typed. Blank is nil, refused at the field.
  def email_name_from(typed)
    typed = typed.to_s.strip.downcase.delete_suffix("@").presence
    typed && address_suffix ? "#{typed.delete_suffix(address_suffix)}#{address_suffix}" : typed
  end

  # One the install names to go by its name alone (Email.bare_names) drops its
  # handle, even one made with it; one made with its handle
  # (Agent.email_name_for) is otherwise already whole. Under the handle with
  # none yet (a self-serve sign-up stopped before it), none.
  def email_local_part
    return email_name unless address_under_handle?
    return bare_name if Agent.addressed_by_bare_name(bare_name) == self
    return email_name if email_name.to_s.include?(".")
    "#{email_name}.#{user.username}" if user&.username.present?
  end

  def bare_name = email_name.to_s.delete_suffix(".#{user&.username}")

  # The agent "marco.maya" names: the one called marco, or once marco or
  # marco.maya, made by the person whose handle is, or was, maya. A handle
  # has no dot, so the last one splits it off. Nil where no agent is called that.
  # A name the install names alone (Email.bare_names) is the one agent called
  # that with its person's handle: marco@ is marco.maya; two such reach neither.
  def self.addressed_by_handle(local_part)
    name, _, handle = local_part.to_s.rpartition(".")
    return addressed_by_bare_name(handle) if name.empty?
    return if handle.empty?
    where(email_name: name).or(once_at(name)).or(once_at(local_part)).includes(:user).find { it.user&.known_as?(handle) } # tenancy-ok: addresses are unique across the install
  end

  def self.addressed_by_bare_name(name)
    name = name.to_s.downcase
    return unless name.in?(DurableAssistants::Email.bare_names)
    # One saved as that name alone holds it, unless its address is under its person's handle (#address_under_handle?).
    return if where(email_name: name).includes(:user, :workspace).any? { !it.address_under_handle? } # tenancy-ok: addresses are unique across the install
    prefix = "#{name}."
    named = where("SUBSTR(email_name, 1, ?) = ?", prefix.length, prefix).includes(:user).select { it.bare_name == name } # tenancy-ok: addresses are unique across the install
    named.sole if named.one?
  end

  # It sends mail through the install's server, or through its own account
  # where it has one it can sign in to.
  # Not from an address it hasn't yet (#email_address): send_email writes from it.
  def sends_email? = (workspace.agents_mail? && email_address.present?) || own_mail?
  def own_mail? = !!mail_account&.usable?

  # Its own account is its only address, where its owner chose so: its
  # address here is neither said to it, sent from nor read for it
  # (Agent::MailAccount, primary).
  def mail_primary? = !!mail_account&.primary?

  # The address its calendar invitations come from and its guests answer:
  # its own account where it can send through it, else its address here,
  # as send_email chooses. Where its account is its only address (primary),
  # its address here is not read for it, so an unusable account means none.
  def invitation_address = own_mail? ? mail_account.address : (email_address unless mail_primary?)

  # Every address an event it organised may name: one written while its
  # account worked still takes answers after it falls back to its address here.
  def invitation_addresses = [ mail_account&.address, (email_address unless mail_primary?) ].compact.uniq

  # The addresses send_email may name to go from (#618): its own account's
  # where it can send through it, and its address here unless the account is
  # its only one, and any it sends from only when named (#630). Never a
  # mailbox it only reads.
  def sending_addresses
    [ (mail_account.address if own_mail?), *named_mail_accounts.select(&:usable?).map(&:address), (email_address unless mail_primary?) ].compact.uniq
  end

  # The address it goes by, as said to it and shown beside it.
  def own_address = mail_primary? ? mail_account.address : email_address

  # Its settings that only the owner of its workspace sees and changes, such
  # as its own mail account: another member uses the agent but cannot point
  # its mail, or the copy of it, elsewhere.
  def owned_by?(person) = person.present? && workspace.owner == person

  # Its address stays while its computer is install-managed SSH, whose folder
  # is named after it (#keeps_computer_folder).
  def email_name_fixed? = !!computer&.configured_ssh?

  # Vault entries its own accounts sign in with: every mail account and
  # calendar server, those it only reads too, its linked calendar, its
  # Telegram bot's token, which as a key would send around every approval, and
  # its workspace's Campfire administrator, who could read every room, and the
  # OAuth app of any of its workspace's connectors (McpServer::Clio). Such a
  # password is for the app to use on the agent's behalf, never for the agent:
  # filled into the same host's webmail, a mailbox's would send around the
  # forced Bcc and every approval, or from a mailbox it may only read.
  # Matched by name as the vault finds one (Passbolt.find_by_name).
  def reserved_sign_in?(name)
    [ *mail_accounts.map(&:vault_entry), *calendar_servers.map(&:vault_entry), linked_calendar_entry, telegram_bot&.vault_entry,
      workspace.campfire_vault_entry, workspace.voipms_vault_entry, *workspace.mcp_servers.where.not(vault_entry: nil).pluck(:vault_entry) ].compact.any? { it.casecmp?(name.to_s) }
  end

  # Its own browser on the host, where the install maps one to it ("17=avery"):
  # a headless Chromium run as its sandbox user (agent/sandbox-browser.mjs).
  # The host's names have no dots.
  def sandbox_browser
    return if workspace&.self_serve?

    mappings = DurableAssistants.config(:pi_durable, :sandbox_browsers).to_s.split(",").filter_map { it.split("=", 2).map(&:strip) if it.include?("=") }
    mine = mappings.select { |agent_id, _| agent_id == id.to_s }
    name = mine.sole.last if mine.one?
    name if name.to_s.match?(/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/) && mappings.count { |_, browser| browser == name } == 1
  end

  # The name is granted live, not stored in the sidecar definition or offered
  # as a tool argument. Only the agent's existing SSH identity can drive it.
  def sandbox_drive_browser
    sandbox_browser if computer && !computer.held? && computer.descriptor&.dig(:provider) == "ssh" &&
      !computer.retains_browser? && !computer.guest_screen_selected?
  end

  # Its own browser on the host, for a fill, only where it has no desktop: with
  # one, visit_website and the desktop tool act on the desktop's browser, so
  # every fill goes to the tab visit_website opened there.
  def browser_without_desktop = (sandbox_browser unless computer&.screen? || computer&.guest_screen_selected?)

  # A guest screen opts out of every other browser, even when unavailable.
  def screen?
    return false if computer&.guest_screen_selected?

    computer&.screen? || computer&.relays_browser? || sandbox_browser.present?
  end

  # The Campfire its bot is on: its workspace's own, or the install's.
  def campfire = workspace.campfire(as: self)

  def to_s = name

  # An office connector the install says is core is core for it too, where it
  # fits: once made, and once moved to another workspace.
  def carry_office_connectors
    workspace.mcp_servers.global.select { it.install_entry&.dig(:loaded) == true }.each { it.make_core_for(self) }
  end


  # Whether a call that asks for approval runs without asking: its
  # workspace's approval policy allows it (its own, or the install's), or the
  # person answered "Always". A send switch takes priority over even an Always
  # for every recipient.
  def allows?(tool)
    return true if tool.always_with_recipients? && !tool.try(:asks_every_send?) && granted_every_recipient?(tool)
    return true if routine_unasked?(tool)
    return false if tool.even_approving_everything?
    # In a self-serve workspace a Slack message goes unasked only by its owner's Always:
    # not because she asked for it, nor by the install's policy.
    return allows_always?(tool) if workspace.self_serve? && tool.try(:slack_message?)
    return true if approvals.allows?(tool)
    # A policy that approves everything runs it; under any other, no stored
    # Always does, whatever the tool says of always?.
    return false if tool.every_time?
    allows_always?(tool)
  end

  # Wake timers in a workspace the install names (APP__ROUTINES_UNASKED_WORKSPACES)
  # are added and removed without a card, at its owner's word.
  def routine_unasked?(tool)
    tool.try(:sets_routines?) &&
      workspace_id.to_s.in?(DurableAssistants.config(:app, :routines_unasked_workspaces, default: []))
  end

  # Whether the person said "Always" to a call like this one: to every call of
  # its tool, or to each recipient it reaches. A call that reaches one more
  # recipient than they allowed asks again.
  def allows_always?(tool)
    return false unless tool.always?
    granted_recipients(tool).include?("") || granted_every_recipient?(tool)
  end

  def granted_every_recipient?(tool)
    tool.recipients.any? && (tool.recipients - granted_recipients(tool)).empty?
  end

  private
    def allowed_without_agreement?(to, because)
      case because
      when :code, :reply then true
      when Conversation::Submission then because.answers_text_from?(to)
      else false
      end
    end

    def granted_recipients(tool) = permissions.where(tool_name: tool.permission_name).pluck(:recipient)

    # A retained browser, or its own on the host, gets what signing in on it
    # needs; the outside link needs no screen and stays with a Sprite's, as before.
    def saved_sign_ins
      return [ Tool::SignInWithSavedPassword ] if computer&.guest_screen_selected?

      computer&.on? && computer.sprites? ? Tool::Catalog::SAVED_SIGN_INS : Tool::Catalog::SAVED_SIGN_INS - Tool::Catalog::SIGN_IN_LINKS
    end

    def remember_sprites
      @sprites = computer&.removal_arguments
      @durable_ids = conversations.pluck(:durable_id).compact
    end

    # Its conversations are forgotten in the sidecar too (ConversationForgetJob), after its Sprites go:
    # removing one needs the conversation the sidecar forgets at its next start.
    def remove_sprites
      arguments, options = @sprites
      if arguments&.second.present?
        ComputerRemovalJob.perform_later(user_id, id, *arguments, **options, forget: true)
      elsif @durable_ids.present?
        ConversationForgetJob.perform_later(user_id, id, @durable_ids)
      end
    end

    def name_email
      self.email_name = Agent.email_name_for(name, user) if email_name.blank?
    end

    def name_handle
      base = name.to_s.parameterize.first(40).delete_suffix("-").presence || "assistant"
      taken = Agent.where(user_id: user_id).where.not(id: id).pluck(:handle) # tenancy-ok: a handle is unique among the agents one person made
      self.handle = (1..).lazy.map { it == 1 ? base : "#{base}-#{it}" }.find { !taken.include?(it) }
    end

    def leave_email_name
      self.former_email_names = (former_email_names | [ email_name_in_database ]) - [ email_name ]
    end

    def keeps_computer_folder
      return unless email_name_fixed?
      errors.add(:email_name, "can’t change while its computer is install-managed SSH: the computer’s folder is named after the address")
    end

    def mail_goes_one_step
      if mail_to_agent == self || mail_to_agent.workspace_id != workspace_id
        errors.add(:mail_to_agent, "must be another agent of the same workspace")
      elsif mail_to_agent.mail_to_agent_id || mail_from_agents.exists?
        errors.add(:mail_to_agent, "can’t be part of a chain: mail goes one step, to an agent that keeps it")
      end
    end

    def within_self_serve_agent_limit
      limit = workspace&.agent_limit_for(user)
      return unless limit && workspace.persisted?
      workspace.lock! # two hires at once each wait for the other's count
      if workspace.agents.count >= limit
        errors.add(:base, :agent_limit, message: "This workspace has reached its limit of #{limit} #{"agent".pluralize(limit)}. Remove one to make another.")
      end
    end

    def tools_are_catalogued
      (Array(tool_names) - Tool::Catalog.names).each { errors.add(:tool_names, "includes #{it}, which is not a tool") }
    end

    def capabilities_are_allowed
      errors.add(:capabilities, "repeat one") if Array(capabilities).uniq.size != Array(capabilities).size
      (Array(capabilities) - Agent.capability_names).each { errors.add(:capabilities, "include #{it}, which is not available") }
    end

    # One fixed line while list_notes is on, never a note's key or body: a note saved from an email can't steer every
    # reply, and saving one leaves the instructions as they were, so the thread gets no new copy of them (docs/prompt-cache.md).
    def notes_listing
      return "" unless tool_names.include?("list_notes") && !tool_off?("list_notes")
      "\n\nYou keep notes. Before asking the person something they may have told you, look with list_notes."
    end

    # One line for each connector that stopped being core for it on its own
    # (Agent::ConnectorMove), saying how to reach its tools now. It changes only
    # when such a move does, which changes its tools anyway (docs/prompt-cache.md).
    def lookup_note
      ids = core_server_ids
      names = connector_moves.includes(:mcp_server).select { it.in_effect?(ids) }.map(&:connector_name).uniq.sort
      return "" if names.empty?
      reach = "find one with tool_search and call it by its name" +
        (codemode? ? ", or from a codemode script find it with searchTools() and call it as tools.<name>(...)" : "")
      "\n\n" + names.map { "#{it}'s tools are looked up now, not among your tools, since they no longer fit beside them: #{reach}." }.join("\n")
    end

    # Live, 7 Dec 2026: asked "show me your screen" by text, she sent a
    # screenshot. Said wherever she has screen_link (#available_own_tools),
    # which is looked up, so its own description is not before her. An agent working with her by text alone needs her at
    # its desktop for what only she can do there, and she would never think to ask for it, so it sends the link unasked.
    def screen_note
      computer&.watchable? && !tool_off?("screen_link") ? "\n\nWhen the person who owns you asks to see or watch your screen, send them the link from screen_link, not a screenshot. " \
        "When you need them at your screen for a sign-in, a check or a step only they can do, #{texts_held? ? "give" : "text"} them one link from screen_link without being asked, then wait for them." : ""
    end

    # Its tool calls run at once (agent/runtime.mjs TOOL_EXECUTION), with or without a computer;
    # inside a codemode script, independent calls must be combined with Promise.all(...) to run concurrently.
    def parallel_calls_note
      note = "\n\nWhen tool calls don't depend on each other (reading several files, searching, fetching multiple issues or messages), " \
        "make them together in one turn: they run at once."
      note += " Inside a codemode script, run independent tool calls concurrently with Promise.all(...) rather than awaiting them one by one." if codemode?
      note
    end

    # Live, 7 Dec 2026: a self-serve assistant told her owner "card 113", a number
    # the owner never sees. Tool results keep the id, which withdraw_card needs.
    def card_note
      workspace.self_serve? ? "\n\nNever tell the owner a card’s number; call it the card on their screen." : ""
    end

    # On the basic plan, its model is BASIC_MODEL (running_model) and its thinking the starter's (running_thinking_level): asked to change them, it says so (Agent::BasicPlan.fixed).
    def basic_plan_note
      return "" unless basic_plan?
      "\n\nWhen your owner asks which plan you're on, answer exactly: #{Agent::BasicPlan.current(self, curly: false)}" \
        "\n\nWhen your owner asks you to change your model, settings or plan, answer exactly: #{Agent::BasicPlan.fixed(workspace, curly: false)}"
    end

    # Its twin: a self-serve agent running on a credential of its owner's own (thinking_credential) says which, and where it changes.
    def own_plan_note
      return "" unless workspace.self_serve? && thinking_credential
      "\n\nWhen your owner asks which plan you're on, or to change it, answer exactly: #{Agent::BasicPlan.current(self, curly: false)}"
    end

    def own_gateway_note
      return "" unless AiGateway.own_gateway_only?(workspace)
      "\n\nThis office uses its own AI gateway, so web search and phone calls are turned off. " \
        "If asked for either, explain plainly that it is turned off because this office uses its own AI gateway."
    end

    # Which address is its owner's, so it never takes theirs for someone new's: only where new recipients are asked about.
    def owner_address_note
      return "" unless workspace.asks_new_recipients?
      "\n\nYour owner’s email address, the one they signed up with, is #{workspace.owner.email}."
    end

    # pi's <available_skills> block (system-prompt.ts formatSkillsForPrompt),
    # names and descriptions only: the bodies are read through read_skill, so
    # the instructions stay short and a skill's edit reaches the next reply.
    # A skill waiting for review, or rejected, is not listed (Skill::Review).
    def skills_listing
      ready = skills.ready.to_a
      return "" if ready.empty?
      entries = ready.map do |skill|
        "  <skill>\n    <name>#{skill.name.encode(xml: :text)}</name>\n    <description>#{skill.description.encode(xml: :text)}</description>\n  </skill>"
      end
      [ "\n\nThe following skills provide specialized instructions for specific tasks.",
        "Use the read_skill tool to load a skill when the task matches its description.", "",
        "<available_skills>", *entries, "</available_skills>" ].join("\n")
    end
end
