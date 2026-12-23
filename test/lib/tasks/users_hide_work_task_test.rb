require "test_helper"
require "rake"

# users:hide_work, run once by the operator of an install that wants Show assistant work off for everyone already
# there, as it is for anyone new. Never a migration: another install on the same code keeps each person's choice.
class UsersHideWorkTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("users:hide_work")
    @showing = %w[ ada bea ].map { User.create!(oidc_sub: it, email: "#{it}@example.test", show_work: true) }
    @hidden = User.create!(oidc_sub: "cam", email: "cam@example.test", show_work: false)
  end

  test "a dry run names the install, counts who would change and changes no one" do
    output = with_setting(:app, :url, "https://ajent.example.test") { run_task }

    assert_equal "https://ajent.example.test: would turn Show assistant work off for 2 of 3 users (CONFIRM=yes turns it off)\n", output
    assert @showing.all? { it.reload.show_work? }
  end

  test "CONFIRM=yes turns it off for everyone who has it on, and a second run changes nothing" do
    with_setting(:app, :url, "https://ajent.example.test") do
      assert_equal "https://ajent.example.test: turned Show assistant work off for 2 of 3 users; 0 still have it on\n", run_task(confirm: "yes")
      assert_equal [ false, false, false ], [ *@showing, @hidden ].map { it.reload.show_work? }
      assert_equal "https://ajent.example.test: turned Show assistant work off for 0 of 3 users; 0 still have it on\n", run_task(confirm: "yes")
    end
  end

  test "anything but CONFIRM=yes is a dry run" do
    run_task(confirm: "1")
    assert @showing.all? { it.reload.show_work? }
  end

  private
    def run_task(confirm: nil)
      saved = ENV["CONFIRM"]
      ENV["CONFIRM"] = confirm
      capture_io { Rake::Task["users:hide_work"].execute }.first
    ensure
      ENV["CONFIRM"] = saved
    end
end
