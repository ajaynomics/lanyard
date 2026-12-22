require "test_helper"
require "active_support/continuous_integration"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# Runs config/ci.rb's real "Tests: Agent sidecar: browsers still alive" step
# inside a real child Ruby process driving ActiveSupport::ContinuousIntegration
# (as bin/ci does), verifying that:
# - a Chrome process outside the CI run's process tree does not fail the step
# - a leaked chromedriver/chromium surviving Tests: System (even in its own
#   pgroup/session after Tests: System exits) fails the step and prints only
#   pid, etime and comm — never command-line arguments.
class CiBrowsersAliveTest < ActiveSupport::TestCase
  CI_CONFIG = Rails.root.join("config/ci.rb").to_s
  PG_CI_CONFIG = Rails.root.join("config/ci/postgresql.rb").to_s
  CI_LIB = File.expand_path("../..", ActiveSupport::ContinuousIntegration.instance_method(:step).source_location.first)

  setup do
    @dir = Dir.mktmpdir("ci-browsers-alive")
    @chromium = File.join(@dir, "chromium")
    @chromedriver = File.join(@dir, "chromedriver")
    File.symlink(RbConfig.ruby, @chromium)
    File.symlink(RbConfig.ruby, @chromedriver)
    @spawned = []
  end

  teardown do
    @spawned.each do |pid|
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
    end
    @spawned.each do |pid|
      Process.waitpid(pid)
    rescue Errno::ECHILD
    end
    FileUtils.remove_entry(@dir) if @dir && Dir.exist?(@dir)
  end

  test "a Chrome outside the CI run's process tree does not fail the step" do
    outside_pid = spawn_fake_browser(@chromium, "--user-data-dir=/tmp/outside-profile")

    output, status = run_ci_browsers_step

    assert status.success?, "expected step to ignore outside chromium #{outside_pid}, got:\n#{output}"
    assert_includes output, "chrome or chromedriver processes alive: 0"
  end

  test "leaked browsers from Tests: System fail the step, print only pid, etime and comm, and exclude outside Chrome" do
    outside_pid = spawn_fake_browser(@chromium, "--user-data-dir=/tmp/outside-profile")
    pids_file = File.join(@dir, "leaked-pids")

    # Simulate bin/rails test:system spawning chromedriver (pgroup: true, as
    # Selenium::WebDriver::ChildProcess does) and chromium (new session), then
    # exiting before the browsers-still-alive step runs.
    leak_hook = <<~RUBY
      r1, w1 = IO.pipe
      driver = Process.spawn(
        #{@chromedriver.inspect}, "-e",
        "$stdout.puts(Process.pid); $stdout.close; sleep 60",
        "--", "--port=9515", "--user-data-dir=/tmp/leaked-driver-secret-arg",
        pgroup: true, in: File::NULL, out: w1, err: File::NULL
      )
      w1.close
      r1.gets
      r1.close

      r2, w2 = IO.pipe
      browser = Process.spawn(
        #{@chromium.inspect}, "-e",
        "Process.setsid; $stdout.puts(Process.pid); $stdout.close; sleep 60",
        "--", "--profile-directory=/tmp/leaked-browser-secret-arg",
        in: File::NULL, out: w2, err: File::NULL
      )
      w2.close
      r2.gets
      r2.close

      File.write(#{pids_file.inspect}, [driver, browser].join("\\n") + "\\n")
    RUBY

    output, status = run_ci_browsers_step(system_hook: leak_hook)
    leaked_driver, leaked_browser = File.read(pids_file).lines.map(&:to_i)
    @spawned.push(leaked_driver, leaked_browser)

    assert_not status.success?, "expected leaked browsers to fail the step, got:\n#{output}"
    assert_includes output, "chrome or chromedriver processes alive: 2"
    assert_match(/\b#{leaked_driver}\b.*\bchromedriver\b/, output)
    assert_match(/\b#{leaked_browser}\b.*\bchromium\b/, output)
    assert_no_match(/\b#{outside_pid}\b/, output)
    assert_no_match(/leaked-driver-secret-arg/, output)
    assert_no_match(/leaked-browser-secret-arg/, output)
  end

  test "an already-exited browser reparented as a zombie is not counted as alive" do
    zombie_file = File.join(@dir, "zombie-pid")
    zombie_hook = <<~RUBY
      r, w = IO.pipe
      child = Process.spawn(
        #{@chromium.inspect}, "-e",
        "$stdout.puts(Process.pid); $stdout.close; $stdin.read",
        in: STDIN, out: w, err: File::NULL
      )
      w.close
      r.gets
      r.close
      File.write(#{zombie_file.inspect}, child.to_s)
    RUBY

    after_system = <<~RUBY
      pid = File.read(#{zombie_file.inspect}).to_i
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      zombie = false
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        status = begin
          File.read("/proc/\#{pid}/status")
        rescue Errno::ENOENT, Errno::ESRCH
          nil
        end
        if status.nil? || status.match?(/^State:\\s*Z/)
          zombie = true
          break
        end
        Thread.pass
      end
      raise "child pid \#{pid} did not become a zombie after 5s" unless zombie
    RUBY

    output, status = run_ci_browsers_step(system_hook: zombie_hook, after_system_hook: after_system)

    assert status.success?, "expected exited zombie not to fail the step, got:\n#{output}"
    assert_includes output, "chrome or chromedriver processes alive: 0"
  end

  test "PostgreSQL CI runs Tests: System after Tests: Rails and catches leaked browsers via check-browsers-alive" do
    outside_pid = spawn_fake_browser(@chromium, "--user-data-dir=/tmp/outside-profile")
    pids_file = File.join(@dir, "pg-leaked-pids")
    steps_file = File.join(@dir, "pg-steps")

    leak_hook = <<~RUBY
      r1, w1 = IO.pipe
      driver = Process.spawn(
        #{@chromedriver.inspect}, "-e",
        "$stdout.puts(Process.pid); $stdout.close; sleep 60",
        pgroup: true, in: File::NULL, out: w1, err: File::NULL
      )
      w1.close
      r1.gets
      r1.close

      r2, w2 = IO.pipe
      browser = Process.spawn(
        #{@chromium.inspect}, "-e",
        "Process.setsid; $stdout.puts(Process.pid); $stdout.close; sleep 60",
        in: File::NULL, out: w2, err: File::NULL
      )
      w2.close
      r2.gets
      r2.close

      File.write(#{pids_file.inspect}, [driver, browser].join("\\n") + "\\n")
    RUBY

    clean_output, clean_status = run_ci_browsers_step(
      config: PG_CI_CONFIG,
      extra_env: { "SCHEMA" => "db/postgresql_ci_schema.rb" },
      steps_file: steps_file
    )
    assert clean_status.success?, "expected PG CI browsers check to pass with only outside chromium #{outside_pid}, got:\n#{clean_output}"
    assert_includes clean_output, "chrome or chromedriver processes alive: 0"

    steps = File.read(steps_file).lines(chomp: true)
    rails_idx = steps.index { it.start_with?("Tests: Rails\t") }
    system_idx = steps.index("Tests: System\tbin/rails test:system")
    browsers_idx = steps.index { it.include?("\tbin/check-browsers-alive") }
    assert rails_idx && system_idx && browsers_idx, "expected Rails, System and check-browsers-alive steps, got: #{steps.inspect}"
    assert_operator rails_idx, :<, system_idx
    assert_operator system_idx, :<, browsers_idx

    leaked_output, leaked_status = run_ci_browsers_step(
      config: PG_CI_CONFIG,
      extra_env: { "SCHEMA" => "db/postgresql_ci_schema.rb" },
      system_hook: leak_hook
    )
    leaked_driver, leaked_browser = File.read(pids_file).lines.map(&:to_i)
    @spawned.push(leaked_driver, leaked_browser)

    assert_not leaked_status.success?, "expected PG CI to fail on leaked browsers, got:\n#{leaked_output}"
    assert_includes leaked_output, "chrome or chromedriver processes alive: 2"
    assert_match(/\b#{leaked_driver}\b.*\bchromedriver\b/, leaked_output)
    assert_match(/\b#{leaked_browser}\b.*\bchromium\b/, leaked_output)
    assert_no_match(/\b#{outside_pid}\b/, leaked_output)
  end

  test "a failing step inside the parallel Checks group fails the whole CI run" do
    pass_output, pass_status = run_ci_checks_group(rubocop: "true")
    assert pass_status.success?, "expected passing Checks group to succeed, got:\n#{pass_output}"
    assert_includes pass_output, "Style: Ruby passed"

    fail_output, fail_status = run_ci_checks_group(rubocop: "false")
    assert_not fail_status.success?, "expected failing step inside parallel Checks group to fail CI, got:\n#{fail_output}"
    assert_includes fail_output, "Style: Ruby failed"
    assert_includes fail_output, "Continuous Integration failed"
  end

  private
    def spawn_fake_browser(executable, *extra_args)
      r, w = IO.pipe
      pid = Process.spawn(
        executable, "-e",
        "$stdout.puts(Process.pid); $stdout.close; sleep 60",
        "--", *extra_args,
        in: File::NULL, out: w, err: File::NULL
      )
      w.close
      ready = r.gets
      r.close
      raise "fake browser failed to start" unless ready&.to_i == pid
      @spawned << pid
      pid
    end

    def run_ci_browsers_step(config: CI_CONFIG, extra_env: {}, steps_file: nil, system_hook: nil, after_system_hook: nil)
      script = <<~RUBY
        require "rbconfig"
        $LOAD_PATH.unshift(#{CI_LIB.inspect})
        require "active_support/continuous_integration"

        class CI < ActiveSupport::ContinuousIntegration
          def initialize
            super
            @recorded_steps = []
          end

          def run(title, subtitle, &block)
            super
          ensure
            if (path = ENV["CI_STEPS_FILE"]) && !path.empty?
              File.write(path, @recorded_steps.join("\\n") + "\\n")
            end
            abort("browsers-still-alive step not found in \#{#{config.inspect}}") unless @checked
          end

          def group(name, parallel: 1, &block)
            super(name, parallel: 1, &block)
          end

          def step(title, *command)
            @recorded_steps << "\#{title}\\t\#{command.join(" ")}"
            case title
            when "Tests: System"
              if (hook = ENV["CI_TEST_SYSTEM_HOOK"]) && !hook.empty?
                r, w = IO.pipe
                pid = Process.spawn(RbConfig.ruby, "-e", hook, in: r)
                r.close
                Process.waitpid(pid)
                w.close
                if (after = ENV["CI_TEST_AFTER_SYSTEM_HOOK"]) && !after.empty?
                  eval(after)
                end
              end
            when /browsers still alive/i
              @checked = true
              super
            end
          end
        end

        load(#{config.inspect})
      RUBY

      # A whole run: a CI_PART inherited from a split CI machine would drop the steps checked here.
      env = {
        "CI_PART" => nil,
        "CI_TEST_SYSTEM_HOOK" => system_hook.to_s,
        "CI_TEST_AFTER_SYSTEM_HOOK" => after_system_hook.to_s,
        "CI_STEPS_FILE" => steps_file.to_s
      }.merge(extra_env)
      Open3.capture2e(env, RbConfig.ruby, "-e", script, chdir: Rails.root.to_s)
    end

    def run_ci_checks_group(rubocop:)
      Dir.mktmpdir("ci-checks-group") do |dir|
        bin = File.join(dir, "bin")
        FileUtils.mkdir_p(bin)
        {
          "rubocop" => rubocop,
          "bundler-audit" => "true",
          "importmap" => "true",
          "brakeman" => "true",
          "gitleaks-check" => "true"
        }.each do |name, cmd|
          path = File.join(bin, name)
          File.write(path, "#!/bin/sh\nexec #{cmd}\n")
          File.chmod(0o755, path)
        end

        script = <<~RUBY
          $LOAD_PATH.unshift(#{CI_LIB.inspect})
          require "active_support/continuous_integration"

          class CI < ActiveSupport::ContinuousIntegration
            def step(*) = nil
          end

          load(#{CI_CONFIG.inspect})
        RUBY

        Open3.capture2e({ "CI_CHANGED_FROM" => "deadbeef" }, RbConfig.ruby, "-e", script, chdir: dir)
      end
    end
end
