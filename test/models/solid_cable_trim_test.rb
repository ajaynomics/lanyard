require "test_helper"

# Production keeps cable messages for config/cable.yml's message_retention, and solid_cable
# trims them in batches: each SolidCable::TrimJob deletes at most trim_batch_size expired rows
# (solid_cable 4.1.0, app/jobs/solid_cable/trim_job.rb), so a short retention never turns
# into one large delete.
class SolidCableTrimTest < ActiveSupport::TestCase
  setup do
    production = Rails.application.config_for(:cable, env: "production")
    SolidCable.configure(**production.except(:adapter, :connects_to))

    # The test environment has no cable database, so solid_cable uses the primary one;
    # the table matches db/cable_schema.rb and goes away with the test's transaction.
    SolidCable::Message.connection.create_table :solid_cable_messages do |t|
      t.binary :channel, limit: 1024, null: false
      t.binary :payload, limit: 536870912, null: false
      t.datetime :created_at, null: false
      t.integer :channel_hash, limit: 8, null: false
    end
    SolidCable::Message.reset_column_information
  end

  teardown do
    SolidCable.reset_configuration!
    SolidCable::Message.reset_column_information
  end

  test "production trims expired cable messages a hundred at a time and keeps the recent ones" do
    assert_equal 10.minutes, SolidCable.message_retention
    assert_equal 100, SolidCable.trim_batch_size
    assert SolidCable.autotrim?

    expired = Array.new(150) { |n| message("expired #{n}", 11.minutes.ago) }
    SolidCable::Message.insert_all(expired)
    SolidCable::Message.insert_all([ message("recent", 9.minutes.ago) ])

    SolidCable::TrimJob.perform_now
    assert_equal 51, SolidCable::Message.count, "one trim deletes one batch of 100"

    SolidCable::TrimJob.perform_now
    assert_equal [ "recent" ], SolidCable::Message.pluck(:payload)

    SolidCable::TrimJob.perform_now
    assert_equal [ "recent" ], SolidCable::Message.pluck(:payload)
  end

  private
    def message(payload, created_at)
      { channel: "conversation_1", payload:, created_at:, channel_hash: SolidCable::Message.channel_hash_for("conversation_1") }
    end
end
