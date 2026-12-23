# Where an agent's conversations run their file and shell tools
# (docs/computers.md). The agent's row is the template: on or off, the kind and the
# notes switch. Each conversation gets its own computer, made the first time it is
# used: for a Sprite, the sidecar names it `<name>-c<conversation id>`. Over
# SSH it is one folder on a real machine, worked in as one Unix user, the same
# for every conversation. Without one that is on, the conversations have no
# file or shell tools at all.
class Computer < ApplicationRecord
  include SizesComputers

  STATES = %w[ off on ].freeze
  # The sidecar reads at most this much of the notes file.
  NOTES_FILE_LIMIT = 32.kilobytes
  # Short enough for a select on a phone; NOTES says the rest under it.
  LABELS = { "local" => "This machine", "sprites" => "A Sprite", "boxd" => "A boxd machine", "ssh" => "A machine over SSH",
             ConfiguredSsh::KIND => "Install-managed SSH" }.freeze
  NOTES = { "local" => "for one trusted person; not isolated", "sprites" => "its own small virtual machine",
            "boxd" => "its own small virtual machine on boxd, with a browser and a screen its owner can watch",
            "ssh" => "a folder on a real machine, as one of its users; not isolated",
            ConfiguredSsh::KIND => "the install sets the machine, user and folder; not isolated" }.freeze
  # What the sidecar accepts (agent/ssh-computers.mjs): a host name or IPv4
  # address, a Unix user name, an absolute folder without `..`.
  SSH_HOST = /\A[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?\z/i
  SSH_USER = /\A[a-z_][a-z0-9_-]{0,31}\z/
  # Historical remake notice stripped from older transcripts by Message.without_notices.
  OLDER_IMAGE = "This computer runs an older image. Its next start brings the newer agent files, such as the new-tab fix. " \
    "Kept computers don't get them; ask the owner to remake those.".freeze
  OLDER_IMAGE_NOTICE = "\n\n<computer_image>\n#{OLDER_IMAGE}\n</computer_image>".freeze

  belongs_to :agent
  broadcasts_refreshes_to :agent

  # Named once the agent has its id: a starter's computer is validated with
  # the new agent, before either is saved.
  before_create :name_after_agent
  before_create :record_image
  before_update :remember_kept_sprite, if: -> { will_save_change_to_provider? || will_save_change_to_state? }
  after_update_commit :stop_kept_sprite

  validates :provider, inclusion: { in: ->(computer) { providers(computer.agent) } }
  validates :state, inclusion: { in: STATES }
  # The prefix of the conversations' Sprite names. A Sprite name is at most 63
  # characters, so this leaves room for "-c" and the conversation id.
  validates :name, format: { with: /\A[a-z0-9][a-z0-9-]{0,49}\z/ }, unless: -> { new_record? && name.nil? }
  normalizes :ssh_host, :ssh_user, :folder, :ssh_browser_relay_user, :ssh_browser_relay_host, :sprite_service, with: -> { it.strip.presence }
  # A Sprite's own Sprites service, by the name deploy gives it (agent/computers.mjs, spritesService); none is the install's.
  validates :sprite_service, format: { with: /\A[a-z][a-z0-9]{0,31}\z/ }, allow_nil: true
  validates :sprite_service, absence: true, unless: :sprites?

  encrypts_content :ssh_user, :ssh_browser_relay_user

  # Filled in one at a time while it is off; all three before it goes on.
  with_options if: :ssh? do
    validates :ssh_host, format: { with: SSH_HOST, message: "must be a host name or an IPv4 address" }, allow_nil: true
    validates :ssh_port, numericality: { only_integer: true, in: 1..65_535 }, unless: :ssh_port_blank?
    validates :ssh_user, format: { with: SSH_USER, message: "must be a Unix user name, such as jordan" }, allow_nil: true
    validates :folder, length: { maximum: 1024 }, format: { with: %r{\A/[^\0\n\r]*\z}, message: "must start with /" }, allow_nil: true
    validate :folder_stays_put
    validate :machine_is_not_anothers
  end
  validates :ssh_host, :ssh_user, :folder, presence: true, if: -> { ssh? && on? }

  with_options if: :ssh? do
    validates :ssh_screen_display, format: { with: /\A:[0-9]{1,3}\z/, message: "must be a local display, such as :0" }, allow_blank: true
    validates :ssh_screen_port, numericality: { only_integer: true, in: 1..65_535 }, allow_blank: true
  end
  validates :ssh_screen_display, :ssh_screen_port, presence: true, if: :guest_screen_selected?
  validate :guest_screen_uses_agent_key, if: :ssh_guest_screen?

  # Its browser behind a relay at the relay's own address (#browser_relay):
  # what the sidecar accepts for a user, a host and a port, all three or none.
  with_options if: -> { ssh? && browser_relay_set? } do
    validates :ssh_browser_relay_user, presence: true, format: { with: SSH_USER, message: "must be a Unix user name, such as relay" }
    validates :ssh_browser_relay_host, presence: true, format: { with: SSH_HOST, message: "must be a host name or an IPv4 address" }
    validates :ssh_browser_relay_port, presence: true
    validates :ssh_browser_relay_port, numericality: { only_integer: true, in: 1..65_535 }, allow_blank: true
    validate :browser_relay_uses_agent_key
  end

  # Its own size, over its workspace's (Computer::Size).
  sizes_computers cpus: :cpus, memory_mib: :memory_mib, disk_mib: :disk_mib

  # The kinds of computer this environment may use (config/pi_durable.yml).
  # The sidecar refuses one it cannot provide as well. A self-serve agent's
  # is a Sprite (or boxd when PI_DURABLE__SELF_SERVE_BOXD is true) or nothing:
  # never a shell on a machine of the install's.
  def self.self_serve_providers
    DurableAssistants.config(:pi_durable, :self_serve_boxd, default: false) ? %w[ sprites boxd ] : %w[ sprites ]
  end

  def self.providers(agent = nil)
    kinds = DurableAssistants.config(:pi_durable, :computers, default: []) - [ ConfiguredSsh::KIND ]
    return kinds & self_serve_providers if agent&.workspace&.self_serve?
    ConfiguredSsh.descriptor(agent) ? kinds + [ ConfiguredSsh::KIND ] : kinds
  end

  # The prefix of its conversations' Sprite names, under its install's own
  # Sprite prefix (.with_install_prefix): what everything that names its
  # Sprites reads, the sidecar's definition, the screen and their removal.
  # What is stored is left as it was. A Sprite left under an older prefix is
  # beyond this install's token, so nothing here makes, wakes or removes it.
  # A screen sign-in in flight is bound to this name (Invocation::SavedSignIn):
  # should it change, that fill is refused as stale and asked again; saved
  # grants don't depend on it.
  def name = self.class.with_install_prefix(super)

  def on? = state == "on" && (!self_serve? || self.class.self_serve_providers.include?(provider))

  # A self-serve agent's Sprite sleeps after 15 minutes idle, so an awake one
  # frees its place under the install's cap on awake computers; every other
  # Sprite never sleeps for idleness (agent/sprites-bridge.mjs, CREATE).
  def self_serve? = agent&.workspace&.self_serve? == true

  def sprites? = provider == "sprites"

  # A boxd machine runs the agent's files, shell and browser like a Sprite,
  # and a screen to watch (#watchable?), without image refresh (agent/boxd-bridge.mjs).
  def boxd? = provider == "boxd"

  # Which platform the sidecar asks, said only for boxd: Sprites is what it
  # assumes, and what an older sidecar knows.
  def platform = ("boxd" if boxd?)

  def ssh? = provider == "ssh"

  def configured_ssh? = provider == ConfiguredSsh::KIND

  def guest_screen_selected? = ssh? && ssh_guest_screen?

  def ssh_screen_settings = ({ display: ssh_screen_display, port: ssh_screen_port } if guest_screen_selected?)

  def ssh_screen_target
    return unless guest_screen_selected? && on? && !held? && !agent.paused? && agent.owned_by?(agent.user)
    return unless ssh_keyring == "agent-#{agent_id}" && Admission.admits?(agent.user.email)

    ssh_screen_settings.merge(ssh: ssh_target)
  end

  # Whether its agent has a screen's browser to drive: its Sprite's, or the
  # Sprite an SSH computer keeps beside it (#retains_browser?).
  def screen? = (on? && sprites?) || retains_browser?

  # Whether its owner can watch its screen (screen_link, the screen page):
  # wherever it has a screen, and on a boxd machine that is on, which has no
  # card or saved sign-in on its screen yet, so it is not #screen?.
  def watchable? = screen? || (on? && boxd?)

  # An SSH computer of either kind keeps its agent's Sprite for the screen:
  # the shell and files run on the machine, the browser and desktop on the
  # Sprite (docs/computers.md, "A screen beside SSH"). Never one held, or a
  # paused agent's, or where the install offers no Sprites.
  def retains_browser?
    (ssh? || configured_ssh?) && !guest_screen_selected? && !relays_browser? && !held? && !agent.paused? &&
      Computer.providers.include?("sprites") && agent.owned_by?(agent.user) &&
      name == Computer.named_after(agent_id) && descriptor.present?
  end

  # The relay's contract, the only one known: implied by a relay being set.
  BROWSER_RELAY_CONTRACT = "kali-browser/1"

  # Its agent's own SSH computer whose browser is behind an SSH relay at the
  # relay's own address (docs/computers.md, "A browser behind a relay"):
  # visits and saved fills go there, and no Sprite is kept beside it. The
  # sidecar reaches it with this computer's keyring, never another's.
  def browser_relay
    return unless ssh? && on? && !held? && !guest_screen_selected? && ssh_keyring == "agent-#{agent_id}"
    return unless ssh_browser_relay_user && ssh_browser_relay_host && ssh_browser_relay_port

    { contract: BROWSER_RELAY_CONTRACT, host: ssh_browser_relay_host, port: ssh_browser_relay_port, user: ssh_browser_relay_user }
  end

  def relays_browser? = browser_relay.present?

  def browser_relay_set? = [ ssh_browser_relay_user, ssh_browser_relay_host, ssh_browser_relay_port ].any?(&:present?)

  # An operator holds the computer while rebuilding its Sprite, from the
  # install's console (docs/agent.md). Until released, nothing wakes or makes
  # it: the sidecar refuses the agent's runs and command connectors (it is in
  # the descriptor) and the screen is refused here.
  def held? = held_at.present?

  def hold! = update!(held_at: Time.current)

  def release!
    with_lock do
      next unless held?

      update!(held_at: nil)
      ActiveRecord.after_all_transactions_commit do
        agent.submissions.where(waiting_for_computer: true, accepted_at: nil).find_each do |submission|
          ConversationDeliveryJob.perform_later(submission)
        end
      end
    end
    true
  end

  # Where an SSH computer works, as a person would type it: jordan@homeserver:/home/jordan/work.
  def ssh_address
    return unless ssh? && ssh_host && ssh_user && folder

    address = "#{ssh_user}@#{ssh_host}:#{folder}"
    ssh_endpoint.key?(:port) ? "#{address} (SSH port #{ssh_port})" : address
  end

  def ssh_endpoint
    endpoint = { host: ssh_host, user: ssh_user, keyring: ssh_keyring }
    ssh_port && ssh_port != 22 ? endpoint.merge(port: ssh_port) : endpoint
  end

  def ssh_endpoint_name = (ssh_endpoint.key?(:port) ? "#{ssh_host}:#{ssh_port}" : ssh_host)

  # Which of the sidecar's SSH key pairs and trusted-host lists this computer
  # uses (agent/ssh-computers.mjs): its agent's own, so a machine that lets one
  # agent in is closed to the person's other agents. One made before keys were
  # per agent keeps its person's (the migration that added the column).
  def ssh_keyring = self[:ssh_keyring].presence || "agent-#{agent_id}"

  # What its Sprites are made with: its own size, else its workspace's, else the install's.
  def size = Size.resolve(own_size, agent.workspace.own_size)

  # The name this install gives the computer of agent `agent_id`, a new one's
  # or an imported Sprite's (Workspace::Import::Table).
  # DEPLOYMENT_ENVIRONMENT tells staging from production; both run RAILS_ENV=production.
  # The "b" and the number are an opaque identifier of a live Sprite (it was
  # the bot's id before the rename): never rebuild it from another prefix.
  # The prefix names this deployment's Sprites on the platform, and its
  # Sprites token is scoped to it, so the prefix alone follows the install
  # (.with_install_prefix).
  def self.named_after(agent_id)
    "#{sprite_prefix}-#{environment}-b#{agent_id}"
  end

  # A name given before its install's Sprites took another prefix, under the
  # install's own: its Sprites token reaches no other, so a Sprite under the
  # older one can't be made or woken (403 scope_violation). The
  # "-<environment>-b<number>" is kept, never rebuilt; a name of any other
  # shape is left as it is.
  def self.with_install_prefix(name)
    kept = name.to_s[/-#{Regexp.escape(environment)}-b\d+\z/]
    kept ? "#{sprite_prefix}#{kept}" : name
  end

  def self.sprite_prefix = DurableAssistants.config(:pi_durable, :sprite_prefix)

  def self.environment = ENV.fetch("DEPLOYMENT_ENVIRONMENT", Rails.env)

  # Whether a Sprite's size is there to set: the install offers Sprites.
  def self.sized? = providers.include?("sprites")

  # The image new Sprites are made from (config/pi_durable.yml).
  def self.current_image = DurableAssistants.config(:pi_durable, :computer_image)

  # The image a new computer's Sprites are made from: a Sprite's, or the one an
  # SSH computer keeps for its screen. A local computer has none.
  def self.image_for(provider) = (current_image unless provider == "local")

  # Asks the platform, through the sidecar, for the image of each of its
  # conversations' Sprites (`bin/rails computers:images`): the only report an
  # SSH computer's kept Sprite gets, since the sidecar wakes it itself only to
  # bring its guest files.
  # How many were recorded, had no image on record, or went unanswered.
  def look_up_images
    agent.conversations.where.not(durable_id: nil).map do |conversation|
      conversation.look_up_sprite_image ? :recorded : :unknown
    rescue DurableAssistants::PiDurable::Client::Error => error
      Rails.error.report(error, handled: true, context: { computer_id: id, conversation_id: conversation.id })
      :unanswered
    end.tally
  end

  def refresh_image(client: DurableAssistants::PiDurable::Client.new, unpulled: nil)
    SpriteRefresh.new(self, client:, unpulled:).call
  end

  # How every call to the sidecar about its Sprite names it: its name prefix and, on a named
  # Sprites service, that service. The sidecar reaches a Sprite on the service its last call named,
  # so each call says it (descriptor, Conversation, SpriteRefresh, ComputerRemovalJob).
  def sidecar_target = { computer: name, service: sprite_service.presence }.compact

  # What ComputerRemovalJob needs to delete this computer's Sprites once the row is gone, as its
  # arguments after the owner and agent, and its options. Every removal takes them from here, so
  # none can leave the service out. Nil when there is no Sprite or boxd machine to remove.
  # An SSH computer's is the Sprite it may keep for its screen (#keeps_screen_sprite?), named alone:
  # the sidecar's DELETE removes a Sprite by name, never the SSH machine.
  def removal_arguments
    durable_ids = agent.conversations.pluck(:durable_id).compact
    if sprites? || boxd? then [ [ name, durable_ids, *platform ], sidecar_target.slice(:service) ]
    elsif keeps_screen_sprite? then [ [ name, durable_ids ], {} ]
    end
  end

  # Whether an SSH computer of either kind may have kept its agent's Sprite beside it for the screen
  # (#retains_browser?), made under its own name on the install's Sprites, while or before it was
  # on, held or paused. Deleting one that was never made is fine (sprites-bridge.mjs destroy).
  def keeps_screen_sprite?
    (ssh? || configured_ssh?) && Computer.providers.include?("sprites") && name == Computer.named_after(agent_id)
  end

  # Whether it keeps a Sprite running for its agent: its own, on, or the one an
  # SSH computer keeps for the screen (#retains_browser?).
  def keeps_sprite? = (on? && sprites?) || retains_browser?

  # What ComputerStopJob needs to stop its Sprites, their files kept, as its
  # arguments after the owner and agent, and its options; nil when it keeps
  # none, or there is no conversation of it on the sidecar.
  def stop_arguments(durable_ids = agent.conversations.pluck(:durable_id).compact)
    [ [ name, durable_ids ], sidecar_target.slice(:service) ] if keeps_sprite? && durable_ids.any?
  end

  # What the sidecar receives in the agent's definition. The notes file switch
  # is in it, so turning it on or off reconfigures the agent like any edit.
  # A Sprite marked keep_image says so, and the sidecar leaves its guest files
  # as its image made them (docs/computers.md, "Guest files"). A self-serve
  # one says idleStop, and is made to sleep when idle.
  def descriptor
    return unless on?
    where = if sprites? || boxd? then { provider: provider, **sidecar_target.transform_keys(computer: :name), **sprite_size, **(keep_image? ? { keepImage: true } : {}), **(self_serve? ? { idleStop: true } : {}) }
    elsif ssh? then ssh_target.merge(provider: "ssh", **(ssh_screen_settings ? { sshScreen: ssh_screen_settings } : {}))
    elsif configured_ssh? then ConfiguredSsh.descriptor(agent)
    else { provider: "local" }
    end
    where&.merge(notesFile: notes_file)&.merge(held? ? { held: true } : {})
  end

  private
    def ssh_target = ssh_endpoint.merge(folder: folder)

    def ssh_port_blank?
      value = ssh_port_before_type_cast
      value.nil? || (value.is_a?(String) && value.blank?)
    end

    def guest_screen_uses_agent_key
      unless ssh? && (self[:ssh_keyring].blank? || ssh_keyring == "agent-#{agent_id}")
        errors.add(:ssh_guest_screen, "requires standard SSH with this agent’s own key")
      end
    end

    # The sidecar reaches the relay with this computer's own keyring, so it is
    # never another agent's key; the machine's screen is another browser.
    def browser_relay_uses_agent_key
      unless ssh_keyring == "agent-#{agent_id}" && !ssh_guest_screen?
        errors.add(:ssh_browser_relay_host, "requires standard SSH with this agent’s own key, without this machine’s screen")
      end
    end

    # Sent only when it is not the install's default, which the sidecar makes
    # without one, so a computer nobody sized is described as before.
    def sprite_size = size.default? ? {} : { size: size.descriptor }

    # Keys and trust are each agent's own, so another person's agent can't
    # get in anyway; this also says so plainly, rather than at the first command.
    def machine_is_not_anothers
      return unless ssh_host && ssh_user
      # The user is compared in Ruby: a sealed one is not equal in SQL.
      others = Computer.joins(:agent).where(provider: "ssh", ssh_host: ssh_host) # tenancy-ok: the only question is whether another person uses this machine and user
        .where.not(agents: { user_id: agent.user_id })
      taken = others.find_each.any? { |computer| computer.ssh_user == ssh_user }
      errors.add(:ssh_user, "is another person’s on #{ssh_host}: ask them, or use a user of your own") if taken
    end

    def folder_stays_put
      errors.add(:folder, "can’t use ..") if folder.to_s.split("/").include?("..")
    end

    # Turned off or switched away, it stops the Sprite it kept: stopped, never
    # deleted (ComputerRemovalJob is for a deleted agent alone).
    # The row as it was: attributes_in_database holds only the changed columns, so the rest are this one's,
    # and its agent is this one's agent.
    def remember_kept_sprite
      before = self.class.new(attributes.merge(attributes_in_database))
      before.association(:agent).target = agent
      @kept_sprite = before.stop_arguments
    end

    def stop_kept_sprite
      arguments, options = @kept_sprite
      @kept_sprite = nil
      ComputerStopJob.perform_later(agent, *arguments, **options) if arguments && !keeps_sprite?
    end

    def name_after_agent
      self.name ||= self.class.named_after(agent_id)
    end

    def record_image
      self.image ||= self.class.image_for(provider)
    end
end
