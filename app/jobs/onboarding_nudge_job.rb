# Every minute (config/recurring.yml), deliberately global: each owner still setting up, welcomed recently
# enough to have a follow-up still to come, gets it as it comes due (Agent::Onboarding#nudge!).
class OnboardingNudgeJob < ApplicationJob
  limits_concurrency key: "onboarding_nudges"

  WINDOW = Agent::Onboarding::SECOND + 1.day

  def perform
    User.where("welcomed_at > :since OR welcome_emailed_at > :since", since: WINDOW.ago).find_each do |user| # tenancy-ok: the clock reads every recent owner
      Agent::Onboarding.new(user.starter).nudge! if user.starter
    end
  end
end
