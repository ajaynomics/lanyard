# Run using bin/ci, locally, before a push to main. This is the whole
# contract: a check that is not a step here does not exist.

require_relative "ci/subreaper"

# CI_PART splits one run across machines: "rails" is everything but System and
# the agent sidecar, "system" is Setup plus System, "agent" is the agent sidecar
# alone, and "app" is everything but the agent sidecar. A CI host may run app beside its
# own agent run. Unset or "all" is the whole run.
part = ENV["CI_PART"].to_s.empty? ? "all" : ENV["CI_PART"]
abort "CI_PART must be all, app, rails, system or agent, not #{part}" unless %w[ all app rails system agent ].include?(part)
rails_part = %w[ all app rails ].include?(part)
system_part = %w[ all app system ].include?(part)

CI.run do
  # The agent part needs neither the image paths nor Rails set up (bin/agent-test).
  step "Build context: Core image paths", "python3 bin/check-core-images --source-paths" unless part == "agent"

  step "Setup", "bin/setup --skip-server" unless part == "agent"

  # Production installs no development or test gems (Dockerfile), so a require
  # of a gem only one of those brings in fails here, not at deploy.
  step "Boot: production eager load without development and test gems", "env", "RAILS_ENV=production", "SECRET_KEY_BASE_DUMMY=1",
    "BUNDLE_WITHOUT=development:test", "bin/rails", "runner", "Rails.application.eager_load!" if rails_part

  group "Checks", parallel: 2 do
    step "Style: Ruby", "bin/rubocop"

    step "Security: Gem audit", "bin/bundler-audit"
    step "Security: Importmap vulnerability audit", "bin/importmap audit"
    step "Security: Brakeman code analysis", "bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error"
    # The commits since CI_CHANGED_FROM (a branch's base); unset, the merge-base with origin/main.
    gitleaks_base = ENV["CI_CHANGED_FROM"].to_s
    if gitleaks_base.empty?
      require "open3"
      merge_base, status = Open3.capture2("git", "merge-base", "origin/main", "HEAD", err: File::NULL)
      head, head_status = Open3.capture2("git", "rev-parse", "HEAD", err: File::NULL)
      base = merge_base.strip
      gitleaks_base = (status.success? && head_status.success? && !base.empty? && base != head.strip) ? base : nil
    end
    if gitleaks_base
      step "Security: Secrets in this change", "bin/gitleaks-check #{gitleaks_base}"
    else
      step "Security: Secrets in this change", "ruby", "-e",
        'abort "gitleaks-check: no base commit (set CI_CHANGED_FROM or ensure origin/main is an ancestor behind HEAD)"'
    end
  end if rails_part

  step "Tests: Rails", "bin/rails test" if rails_part

  # Its own step, never folded into "Tests: Rails": `bin/rails test test/`
  # would pull test/system into that parallelized run.
  step "Tests: System", "bin/rails test:system" if system_part
  step "Tests: Seeds", "env RAILS_ENV=test bin/rails db:seed:replant" if rails_part

  # App-specific steps (another runtime's tests, a conformance suite) go here.
  # Not silent: fails CI if any browser or driver from this run survived System
  # before sidecar starts.
  step "Tests: Agent sidecar: browsers still alive", "bin/check-browsers-alive", Process.pid.to_s unless part == "agent"
  step "Tests: Agent sidecar", "bin/agent-test" if %w[ all agent ].include?(part)
  step "Tests: Host forge wrapper", "env PYTHONPATH=forge_wrapper python3 -B -m unittest discover -s forge_wrapper/tests" if rails_part
end
