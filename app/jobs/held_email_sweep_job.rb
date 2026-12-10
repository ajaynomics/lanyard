# Every minute (config/recurring.yml), deliberately global: mail held before
# sending hours went, whoever's it is (HeldEmail.sweep). Removed in the deploy
# after 0 held or sending.
class HeldEmailSweepJob < ApplicationJob
  limits_concurrency key: "held_email_sweep"

  def perform = HeldEmail.sweep
end
