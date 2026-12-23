require "test_helper"

# Records owned by a workspace are reached through their owner, never
# globally, and never through default_scope, which leaks through
# unscoped, joins, and jobs that run without a Current. A convention alone will
# not hold; this test is the enforcement.
#
# It fails on any bare `Model.find` / `find_by` / `where` / ... against an
# owned model, or one reached through one, anywhere in app/ that runs Ruby
# (channels, controllers, helpers, jobs, mailboxes, mailers, models) or lib/. Those go through the owner (Current.workspace.agents.find,
# which reaches the agents of the workspace the request works in, or
# Current.user.agents.find, those of the workspaces the person is in) or a record already
# reached that way, so an id from another owner is not found. What stays a
# person's own (PERSONAL_MODELS) is held to the same rule through the person.
#
# A query that is genuinely global opts out with a reason on the same line:
#
#   Run.where(status: "streaming") # tenancy-ok: the reaper sweeps every owner's runs
#
# To adopt it in an app: set OWNER_COLUMN and list the models below. The lists
# start empty because a new app has no records; every model added later has to
# be placed in one of them, which is the point.
class TenancyScopingTest < ActiveSupport::TestCase
  # The column that makes a record owned: the workspace (docs/design/workspaces.md).
  OWNER_COLUMN = "workspace_id".freeze

  # Records that carry OWNER_COLUMN.
  OWNED_MODELS = %w[
    Agent Workspace::Membership Workspace::Invitation Workspace::InstallConnector Workspace::Import Workspace::ContactRoute Workspace::Revision Workspace::Proposal McpServer ModelUsage Workspace::CampfireRoom Workspace::MailDomain
    Workspace::AgentSetup Workspace::ApprovalChange Agent::VoiceCall::Report SavedSignInGrant Workspace::OutboundContact
  ].freeze

  # The column that makes a record a person's own rather than the workspace's.
  PERSONAL_COLUMN = "user_id".freeze

  # Records that stay a person's, each carrying PERSONAL_COLUMN: their
  # browsers, phones and watches, and what their Share sheet handed over.
  PERSONAL_MODELS = %w[
    Push::Subscription Push::Device Push::Attempt Watch Share ApprovalPhone Session
  ].freeze

  # Membership belongs to the account; a workspace can be accountless during expansion.
  ACCOUNT_OWNED_MODELS = %w[ Account::Membership ].freeze

  # The owner model itself when it is a tenant (Organization): it has no
  # OWNER_COLUMN, but reaching it unscoped is reaching every tenant.
  TENANT_ROOTS = %w[
    User Workspace Account
  ].freeze

  # No OWNER_COLUMN of their own: each belongs to an owned record, so reaching
  # one is reaching that owner's records. Scanned all the same.
  REACHED_THROUGH_OWNER = %w[
    Conversation Agent::Revision Note MemoryLine Invocation Approval ApprovalText Answer Message Computer Skill Skill::BundledFile Prompt ConcourseAgent PeerTask Routine CampfireBot TelegramBot TelegramMessage
    Permission Document Document::Version Upload PaymentRequest Helper Workflow Workflow::Run Workflow::Step
    Agent::CoreConnector Agent::ConnectorMove Conversation::Submission Agent::MailAccount Agent::MailAccount::Folder Agent::CalendarServer ScreenPass
    SignInLink Dispatch McpClientSecretSetup GoogleAccountStart Agent::GmailInbox Agent::GmailInbox::Receipt GmailReplyGrant
    Agent::PilotBudget Agent::PilotBudget::Reservation Agent::PilotBudget::Alert
    Agent::VoiceCall Agent::NotificationPreference OutboundCall Credential ReceivedText Page Page::Response Voicemail
  ].freeze

  # Reached through an owner while it has one, and kept without one, stamped, after that owner goes, until a
  # GLOBAL_SWEEP removes it: the parent is optional only by that stamp (validates presence unless it), never otherwise.
  # OutboundCall: a deleted agent's calls, kept 90 days for the workspace's record, then purged (#1533).
  KEPT_AFTER_OWNER = { "OutboundCall" => %w[ agent_deleted_at OutboundCallPurgeJob ] }.freeze
  # Deliberately not owned, each with the reason beside it.
  GLOBAL_MODELS = %w[
    Ahoy::Visit Ahoy::Event PhoneNumberOrder Agent::AdminView WaitlistEntry MailboxPlace TelnyxNumber
  ].freeze
  # Ahoy's visits and events: a visit starts before anyone signs in, so it may
  # have no person. Nothing on a page reads them; the operator does.
  # PhoneNumberOrder is what the install's own account spent, kept when the agent goes, for its monthly cap.
  # Agent::AdminView is the install's admins' record of opening an agent's thread, kept when the agent goes.
  # WaitlistEntry is an email the install's access list turned away, before it has any person or workspace.
  # MailboxPlace is where the install's own catch-all box has been read to: the box is the install's, not a workspace's.
  # TelnyxNumber is one of the install's own Telnyx numbers and its messaging profile, kept with the number, not an agent.

  # Jobs that take a record (as a GlobalID) rather than an id are scoped by
  # construction. A job with no arguments is a sweep over everyone's records
  # and must be named here and say "deliberately global" in its source.
  GLOBAL_SWEEPS = %w[
    ConcourseSweepJob
    EmailFetchJob
    CatchAllFetchJob
    RoutineJob
    InstallConnectorsJob
    ConversationRecoveryJob
    WorkflowSweepJob
    ShareSweepJob
    UploadSweepJob
    PaymentRequestSweepJob
    DocumentPurgeJob
    AlarmSweepJob
    FailedJobsAlertJob
    ForgottenConversationsCheckJob
    ClioTokenRefreshJob
    SpriteRefreshJob
    PhoneNumberSweepJob
    OnboardingNudgeJob
    OutboundCallPurgeJob
    TelnyxVoicemailSweepJob
  ].freeze

  # Jobs whose argument is an outside provider's id, not a record of ours:
  # nothing is found by it here, and what it names is read from the provider.
  OUTSIDE_IDS = {
    "ComputerRemovalJob" => "a deleted owner's id, whose row may be gone by the time the job runs: it reads no row, only names the Sprites to delete",
    "ConversationForgetJob" => "a deleted owner's id, whose row may be gone by the time the job runs: it reads no row, only names the conversations the sidecar forgets",
    "ApprovalTextReplyJob" => "voip.ms's id for a text to an agent's number, with what its callback said of it or read back from voip.ms (Voipms.received_text)",
    "TextReceiveJob" => "voip.ms's id for a text to an agent's number that wasn't an approval answer, with what its callback said of it or read back from voip.ms (Voipms.received_text)",
    "TelnyxDeliveryReportJob" => "Telnyx's unique message UUID from a signed message.finalized delivery report webhook",
    "GoogleGrantRevokeJob" => "a removed Google connector's sign-in, encrypted: its record is gone, and the grant at Google spans workspaces"
  }.freeze

  UNSCOPED_CALLS = %w[
    find find_by find_by! where all first last count exists?
    find_or_create_by find_or_create_by! find_or_initialize_by
    sole take pluck pick select find_signed find_signed! update_all delete_all destroy_all
    insert_all insert_all! upsert_all
  ].freeze

  SCANNED_GLOBS = [
    "app/channels/**/*.rb",
    "app/controllers/**/*.rb",
    "app/helpers/**/*.rb",
    "app/jobs/**/*.rb",
    "app/mailboxes/**/*.rb",
    "app/mailers/**/*.rb",
    "app/models/**/*.rb",
    "lib/**/*.rb"
  ].freeze

  OPT_OUT = /#\s*tenancy-ok:\s*\S/

  test "nothing reaches an owned record globally" do
    offenses = scan_for_offenses

    assert_empty offenses, <<~MESSAGE
      Unscoped access to owned models:

      #{offenses.join("\n")}

      Reach these through the owner or a record already inside one. If the
      query is genuinely global, append "# tenancy-ok: <reason>" to the line.
    MESSAGE
  end

  test "no model declares default_scope" do
    offenders = Rails.root.glob("app/models/**/*.rb").select { |path| path.read.match?(/^\s*default_scope\b/) }

    assert_empty offenders.map(&:to_s), "default_scope leaks through unscoped, joins, and jobs; scope through associations"
  end

  test "every record is owned, a person's own, reached through an owner, or deliberately global" do
    with_owner, without_owner = application_records.partition { |klass| klass.column_names.include?(OWNER_COLUMN) }
    owned = with_owner.reject { |klass| GLOBAL_MODELS.include?(klass.name) }
    personal = PERSONAL_MODELS.map(&:constantize)

    assert_equal OWNED_MODELS.sort, owned.map(&:name).sort,
      "A record with #{OWNER_COLUMN} belongs in OWNED_MODELS, or in GLOBAL_MODELS with a reason"
    assert_equal (REACHED_THROUGH_OWNER + PERSONAL_MODELS + ACCOUNT_OWNED_MODELS + GLOBAL_MODELS + TENANT_ROOTS).sort, (without_owner + (with_owner - owned)).map(&:name).sort,
      "A new record without #{OWNER_COLUMN} must say how it reaches an owner, that it is a person's own, or why it is global"

    owned.each do |klass|
      assert_not klass.columns_hash[OWNER_COLUMN].null, "#{klass.name}.#{OWNER_COLUMN} must be NOT NULL"
    end
    personal.each do |klass|
      assert_not klass.columns_hash.fetch(PERSONAL_COLUMN).null, "#{klass.name}.#{PERSONAL_COLUMN} must be NOT NULL"
    end
    ACCOUNT_OWNED_MODELS.each do |name|
      assert_not name.constantize.columns_hash.fetch("account_id").null, "#{name}.account_id must be NOT NULL"
    end
  end

  test "a record reached through an owner cannot exist without one" do
    scanned = OWNED_MODELS + PERSONAL_MODELS + REACHED_THROUGH_OWNER + TENANT_ROOTS

    REACHED_THROUGH_OWNER.each do |name|
      klass = name.constantize
      parents = klass.reflect_on_all_associations(:belongs_to).reject { it.options[:optional] && !kept_after_owner?(klass, it) }

      assert parents.any? { |reflection| owner_names(name, reflection).all? { scanned.include?(it) } },
        "#{name} needs a required belongs_to to an owned record"
    end
    pass if REACHED_THROUGH_OWNER.empty? # nothing to check until the first record is added
  end

  test "a record kept after its owner goes is still reached through one, and a named sweep removes it" do
    KEPT_AFTER_OWNER.each do |name, (stamp, sweep)|
      assert_includes REACHED_THROUGH_OWNER, name, "#{name} is scanned like any record reached through an owner"
      assert_includes name.constantize.column_names, stamp
      assert_includes GLOBAL_SWEEPS, sweep, "#{sweep} removes #{name} once kept long enough"
    end
  end

  test "every job takes the record it works on, or is a named global sweep" do
    sweeps, record_jobs = app_jobs.partition { |job| required_perform_arguments(job).empty? }

    assert_equal GLOBAL_SWEEPS.sort, sweeps.map(&:name).sort,
      "A new job without arguments joins GLOBAL_SWEEPS and says why"

    # A record crosses the queue as its GlobalID: the worker finds that row and
    # no other, owner and all. A bare id would be looked up again, unscoped.
    models = application_records.map { |klass| klass.model_name.element }
    record_jobs.reject { OUTSIDE_IDS.key?(it.name) }.each do |job|
      first = required_perform_arguments(job).first
      assert_includes models, first, "#{job.name}#perform takes #{first}; pass the record, not its id"
    end
  end

  test "global sweeps say they are deliberately global" do
    GLOBAL_SWEEPS.each do |name|
      assert_match(/deliberately global/i, Rails.root.join("app/jobs/#{name.underscore}.rb").read, name)
    end
    pass if GLOBAL_SWEEPS.empty? # nothing to check until the first sweep is added
  end

  test "the scan detects a violation" do
    models = %w[Trip Trip::Reading]

    assert_equal 1, offenses_in("app/controllers/fake_controller.rb", "    @trip = Trip.find(params[:id])\n", models).size
    assert_equal 1, offenses_in("app/models/fake.rb", "    Trip::Reading.where(trip_id: id)\n", models).size
    assert_equal 1, offenses_in("app/models/fake.rb", "    Trip.exists?(id)\n", models).size
    assert_equal 1, offenses_in("app/models/fake.rb", "    Trip.find_by_slug(id)\n", models).size
    assert_equal 1, offenses_in("app/models/fake.rb", "    Trip.pick(:id) # tenancy-ok:\n", models).size, "an opt-out needs a reason"

    assert_empty offenses_in("app/controllers/fake_controller.rb", "    current_user.trips.find(params[:id])\n", models)
    assert_empty offenses_in("app/models/fake.rb", "    Trip.where(x: 1) # tenancy-ok: a reason\n", models)
    assert_empty offenses_in("app/models/fake.rb", "    # Trip.find(id) in a comment\n", models)
    assert_empty offenses_in("app/models/fake.rb", "    Trip::Extractor.for(kind)\n", models)
  end

  private
    # A polymorphic owner names the types it allows in its model's OWNERS.
    def owner_names(name, reflection)
      reflection.polymorphic? ? name.constantize::OWNERS : [ reflection.klass.name ]
    end

    def application_records
      Rails.application.eager_load!
      ApplicationRecord.descendants.reject { |klass| klass.abstract_class? || klass.name.blank? }
    end

    def app_jobs
      Rails.application.eager_load!
      root = Rails.root.join("app/jobs").to_s
      ApplicationJob.descendants.select { |job| job.instance_method(:perform).source_location&.first&.start_with?(root) }
    end

    def required_perform_arguments(job)
      job.instance_method(:perform).parameters.filter_map { |type, name| name.to_s if type == :req }
    end

    def scan_for_offenses
      SCANNED_GLOBS.flat_map { |glob| Rails.root.glob(glob) }.flat_map do |path|
        offenses_in(path.relative_path_from(Rails.root).to_s, path.read, OWNED_MODELS + PERSONAL_MODELS + ACCOUNT_OWNED_MODELS + TENANT_ROOTS + REACHED_THROUGH_OWNER)
      end
    end

    # Longest names first, so Trip::Reading is caught whole rather than read as
    # Trip. The lookbehind keeps Foo::Trip from counting as Trip; the lookahead
    # stands in for \b, which never matches after `?`, and keeps a bare find_by
    # from matching inside a dynamic finder, caught whole. With no models the
    # union matches nothing.
    def offenses_in(relative_path, source, models)
      pattern = /(?<![\w:])(#{Regexp.union(models.sort_by { |name| -name.length })})\.(#{Regexp.union(UNSCOPED_CALLS)}(?![\w?!])|find_by_\w+)/

      source.lines.each_with_index.filter_map do |line, index|
        next if line.match?(OPT_OUT) || line.strip.start_with?("#")
        next unless line.match?(pattern)

        "  #{relative_path}:#{index + 1}  #{line.strip}"
      end
    end

    # An optional belongs_to the record still requires until it is stamped kept (KEPT_AFTER_OWNER).
    def kept_after_owner?(klass, reflection)
      stamp, = KEPT_AFTER_OWNER[klass.name]
      stamp && klass.validators_on(reflection.name).any? do |validator|
        validator.kind == :presence && validator.options[:unless] == :"#{stamp}?" && validator.options.except(:unless).empty?
      end
    end
end
