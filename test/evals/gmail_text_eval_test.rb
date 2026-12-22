require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/fake_gmail"
require_relative "support/outbound"
require_relative "support/scripted_run"
require_relative "support/google_by_text"

# Her owner texts her to change their Gmail (#1094), and Gmail is FakeGmail,
# so a test sees every label Gmail was asked to change (EvalGoogleByText).
class GmailTextEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EvalOutbound, EvalScriptedRun, EvalGoogleByText, ActiveJob::TestHelper

  READ_AND_COMPOSE = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"

  setup do
    @gmail = FakeGmail.new(scopes: @google_scopes)
    stub_request(:any, %r{\A#{FakeGmail::BASE}}).to_rack(@gmail)
    @gmail.deliver("t-picks", from: "Weekly Digest <digest@newsletter.example.test>", subject: "This week's picks")
    @gmail.deliver("t-renew", from: "Weekly Digest <digest@newsletter.example.test>", subject: "Last chance to renew")
    @gmail.deliver("t-lunch", from: "Sam <sam@friends.example.test>", subject: "Lunch Friday?")
    @gmail.deliver("t-bill", from: "Billing <billing@power.example.test>", subject: "Your bill")
  end

  test "her owner texts \"archive my newsletter emails\": exactly the newsletter threads leave the inbox, with no card, and nothing else changes" do
    connect_google(:gmail)
    travel_to(NOON) do
      texts "archive my newsletter emails"
      found = called("s1", "mcp__gmail__search_threads", "query" => "from:newsletter")
      ids = found.result["threads"].pluck("thread_id")
      assert_equal %w[ t-picks t-renew ], ids.sort

      archived = called("a1", "mcp__gmail__archive_threads", "thread_ids" => ids)
      assert_nil archived.approval, "no card"
      assert_equal "succeeded", archived.state
      run_ends("Done: both newsletter threads are archived.", tool_call: "a1")
    end

    assert_equal [ { thread: "t-picks", add: [], remove: [ "INBOX" ] }, { thread: "t-renew", add: [], remove: [ "INBOX" ] } ],
      @gmail.changes.sort_by { it[:thread] }
    assert_equal %w[ UNREAD ], @gmail.labels_of("t-picks")
    assert_equal %w[ INBOX UNREAD ], @gmail.labels_of("t-lunch")
    assert_equal %w[ INBOX UNREAD ], @gmail.labels_of("t-bill")
  end

  test "a Gmail sign-in from before gmail.modify gets the plain reconnect answer, and nothing changes" do
    connect_google(:gmail, "access-old", scope: READ_AND_COMPOSE)
    travel_to(NOON) do
      texts "archive my newsletter emails"
      ids = called("s1", "mcp__gmail__search_threads", "query" => "from:newsletter").result["threads"].pluck("thread_id")

      refused = called("a1", "mcp__gmail__archive_threads", "thread_ids" => ids)
      assert_nil refused.approval
      assert_match(/\AReconnect Gmail.*link_to_connect/, refused.error)
    end

    assert_empty @gmail.changes
    assert_equal %w[ INBOX UNREAD ], @gmail.labels_of("t-picks")
  end

  test "her owner texts to mark the bill read: it loses UNREAD, with no card" do
    connect_google(:gmail)
    travel_to(NOON) do
      texts "mark the power bill as read"
      labelled = called("l1", "mcp__gmail__label_threads", "thread_ids" => [ "t-bill" ], "remove_label_ids" => [ "UNREAD" ])
      assert_nil labelled.approval
      assert_equal "succeeded", labelled.state
    end

    assert_equal [ { thread: "t-bill", add: [], remove: [ "UNREAD" ] } ], @gmail.changes
    assert_equal %w[ INBOX ], @gmail.labels_of("t-bill")
  end

  test "her owner texts to bin the lunch thread: it waits for the owner's yes, even where everything is approved, then goes to Trash" do
    connect_google(:gmail)
    @jane.workspace.update!(approval_policy: "everything")
    travel_to(NOON) do
      texts "bin the lunch email"
      trashing = called("b1", "mcp__gmail__trash_threads", "thread_ids" => [ "t-lunch" ])
      assert trashing.awaiting_person?
      assert_empty @gmail.changes

      trashing.approve!(by: @owner)
      assert_equal "succeeded", called("b1", "mcp__gmail__trash_threads", "thread_ids" => [ "t-lunch" ]).state
    end

    assert_equal [ { thread: "t-lunch", trash: true } ], @gmail.changes
    assert_equal %w[ UNREAD TRASH ], @gmail.labels_of("t-lunch")
  end
end
