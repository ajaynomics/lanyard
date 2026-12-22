# Removes one person and all only they own, so the same sign-in can sign up
# again from scratch (bin/rails users:purge): their agents, then their
# workspaces, then them, each through its own destroy, so an agent's number
# goes back to the pool (Agent's before_destroy) and nothing is left that
# names them. Meant for a test sign-up, so it refuses anyone a purge would
# reach past: a workspace shared with someone else, an agent made in another's
# workspace, a Campfire bot or a running helper (whose removal calls out), or
# a row elsewhere that still names them.
#
# An agent's Sprites are removed first, in the run itself (a Sprite that can't
# be removed stops the purge with nothing removed), followed by their Link
# wallet, and then all rows in one transaction (whose commit enqueues Google
# grant revocation via McpServer::GoogleRevocation).
class User::Purge
  attr_reader :user

  def initialize(user)
    @user = user
  end

  def workspaces = user.workspaces.reload.to_a # read fresh: a rolled-back run leaves its records marked destroyed
  def agents = Agent.where(workspace: workspaces).or(user.made_agents).to_a # tenancy-ok: the purged person's own workspaces and agents; one table, so each once (DISTINCT fails on PostgreSQL json)

  # Why not, or nil.
  def refusal(except_users: [], except_agents: [])
    return "is excepted" if except_users.include?(user.id)
    return "has an excepted agent" if agents.any? { except_agents.include?(it.id) }
    return "shares a workspace" if Workspace::Membership.where(workspace: workspaces).where.not(user: user).exists? # tenancy-ok: the purged person's own workspaces
    return "made an agent in another's workspace" if user.made_agents.where.not(workspace: workspaces).exists?
    return "has a Campfire bot" if agents.any?(&:campfire_bot)
    "has a running helper" if agents.any? { it.helpers.running.exists? }
  end

  # Rows removed by table, from a run rolled back: the real run's own test. A
  # row elsewhere that still names them refuses it.
  def counts
    removed = nil
    ActiveRecord::Base.transaction do
      removed = counting { destroy }
      raise ActiveRecord::Rollback
    end
    removed
  rescue ActiveRecord::InvalidForeignKey, ActiveRecord::DeleteRestrictionError
    raise Refused, "is still named by another's records"
  end

  # What a purge leaves at outside services, which no callback revokes.
  def upstream
    { "OAuth connectors" => (user.mcp_servers.to_a + workspaces.flat_map(&:mcp_servers)).uniq.count { !(it.google && it.oauth_tokens&.dig("refresh_token").present?) && (it.oauth_tokens.present? || it.token.present?) },
      "Concourse identities" => agents.sum { it.concourse_agents.size },
      "mailboxes" => agents.count(&:mailbox_created_at) }
  end

  # Approved invitations to their email in others' workspaces: these stay, and
  # signing up again then joins those rather than starting a fresh self-serve one.
  def invitations = Workspace::Invitation.approved.where("lower(email) = ?", user.email.to_s.downcase).where.not(workspace: workspaces).ids # tenancy-ok: invitations to the purged person's email, listed by id

  def purge!
    counts
    remove_sprites
    user.disconnect_wallet!
    ActiveRecord::Base.transaction { destroy }
  end

  class Refused < StandardError; end

  private
    # The workspaces are read first: an agent's destroy can take the membership that finds them.
    def destroy
      spaces = workspaces
      agents.each(&:destroy!)
      spaces.each { it.reload.destroy! }
      User.find(user.id).destroy! # tenancy-ok: the purged person, read fresh after their agents and workspaces went
    end

    def remove_sprites
      agents.each do |agent|
        arguments, options = agent.computer&.removal_arguments
        next unless arguments

        ComputerRemovalJob.new.perform(user.id, agent.id, *arguments, **options)
        agent.computer.destroy! # removed: the agent's own destroy then queues no removal
      end
    end

    def counting
      connection = ActiveRecord::Base.connection
      tables = connection.tables - %w[ schema_migrations ar_internal_metadata ]
      count = -> { tables.to_h { [ it, connection.select_value("SELECT COUNT(*) FROM #{connection.quote_table_name(it)}").to_i ] } }
      before = count.()
      yield
      after = count.()
      before.filter_map { |table, rows| [ table, rows - after[table] ] if rows != after[table] }.sort.to_h
    end
end
