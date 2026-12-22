require "test_helper"

# Agents 16-18 on a live install waited at the cap with nothing to ask again: the
# sweep asks for each self-serve agent still without a number, with ordering on.
class PhoneNumberSweepJobTest < ActiveJob::TestCase
  setup do
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com")
    @owner.personal_workspace.update!(self_serve: true)
    # Signed up with a mobile given (Agent#ready_for_number?).
    ApprovalPhone.hold(@owner, "6045550199", agent: User.create!(oidc_sub: "holder", email: "holder@example.com").start_agent("Holder"), text_consent: true)
    @waiting = @owner.start_agent("Scout")
    @numbered = @owner.start_agent("Pip").tap { it.update_column(:phone_number, "4165550100") }
  end

  test "each self-serve agent with no number is asked for one again; one with a number, or outside self-serve, is not" do
    lanyard = User.create!(oidc_sub: "lanyard", email: "ops@example.com").start_agent("Ops")
    ordering_on do
      PhoneNumberSweepJob.perform_now
    end
    asked = enqueued_jobs.select { it["job_class"] == "PhoneNumberOrderJob" }.map { GlobalID::Locator.locate(it["arguments"].first["_aj_globalid"]) }
    assert_includes asked, @waiting
    assert_not_includes asked, @numbered
    assert_not_includes asked, lanyard
  end

  test "with ordering off, nothing is asked" do
    PhoneNumberSweepJob.perform_now
    assert_no_enqueued_jobs only: PhoneNumberOrderJob
  end

  test "it runs on the install's schedule" do
    assert_equal "PhoneNumberSweepJob", Rails.root.join("config/recurring.yml").read.then { YAML.safe_load(it, aliases: true) }.dig("production", "phone_number_sweep", "class")
  end

  private
    def ordering_on(&block)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 100) do
          with_setting(:voipms, :order_routing, "account:100001_agents") { with_setting(:voipms, :order_pop, "16", &block) }
        end
      end
    end
end
