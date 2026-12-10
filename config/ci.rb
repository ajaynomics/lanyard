# Run using bin/ci, locally, before a push to main. This is the whole
# contract: a check that is not a step here does not exist.

CI.run do
  step "Build context: Core image paths", "python3 bin/check-core-images --source-paths"

  step "Setup", "bin/setup --skip-server"

  step "Style: Ruby", "bin/rubocop"

  step "Security: Gem audit", "bin/bundler-audit"
  step "Security: Importmap vulnerability audit", "bin/importmap audit"
  step "Security: Brakeman code analysis", "bin/brakeman --quiet --no-pager --exit-on-warn --exit-on-error"
  # The commits since CI_CHANGED_FROM (a branch's base); unset, the last commit.
  step "Security: Secrets in this change", "bin/gitleaks-check #{ENV["CI_CHANGED_FROM"].to_s.empty? ? "HEAD~1" : ENV["CI_CHANGED_FROM"]}"

  step "Tests: Rails", "bin/rails test"

  # Its own step, never folded into "Tests: Rails": `bin/rails test test/`
  # would pull test/system into that parallelized run.
  step "Tests: System", "bin/rails test:system"
  step "Tests: Seeds", "env RAILS_ENV=test bin/rails db:seed:replant"

  # App-specific steps (another runtime's tests, a conformance suite) go here.
  step "Tests: Agent sidecar", "bin/agent-test"
  step "Tests: Host forge wrapper", "env PYTHONPATH=forge_wrapper python3 -B -m unittest discover -s forge_wrapper/tests"
end
