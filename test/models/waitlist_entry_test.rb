require "test_helper"

class WaitlistEntryTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper
  test "keeps an email once, however it is cased" do
    first = WaitlistEntry.add("Stranger@Example.net")
    again = WaitlistEntry.add("stranger@example.net")

    assert_equal first, again
    assert_equal [ "stranger@example.net" ], WaitlistEntry.pluck(:email)
  end

  test "keeps no blank or overlong email" do
    assert_nil WaitlistEntry.add("")
    assert_nil WaitlistEntry.add("#{"a" * 250}@example.net")
    assert_equal 0, WaitlistEntry.count
  end

  test "keeps an email of 254 characters, the longest an address can be, and none longer" do
    assert WaitlistEntry.add("#{"a" * 242}@example.net")
    assert_nil WaitlistEntry.add("#{"b" * 243}@example.net")
  end

  test "a new entry emails each install admin once, naming who asked; trying again emails no one" do
    with_setting(:access, :admins, %w[ first-admin@example.test second-admin@example.test ]) do
      with_setting(:mail, :smtp_address, "smtp.example.test") do
        assert_enqueued_email_with WaitlistMailer, :joined, args: ->(args) { args.last == "first-admin@example.test" } do
          assert_enqueued_emails(2) { WaitlistEntry.add("waiting@example.net") }
        end
        assert_no_enqueued_emails { WaitlistEntry.add("Waiting@example.net") }
      end
    end
  end

  test "sends nothing without the install's mail server, as in test" do
    with_setting(:access, :admins, %w[ first-admin@example.test ]) do
      assert_no_enqueued_emails { assert WaitlistEntry.add("waiting@example.net") }
    end
  end

  test "a second Let in from a stale copy neither moves admitted_at nor emails again" do
    entry = WaitlistEntry.add("waiting@example.net")
    stale = WaitlistEntry.find(entry.id)

    with_setting(:mail, :smtp_address, "smtp.example.test") do
      assert_enqueued_emails(1) do
        entry.admit!
        travel(1.minute) { stale.admit! }
      end
    end
    assert_equal entry.admitted_at, entry.reload.admitted_at
  end
end
