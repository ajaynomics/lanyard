require "test_helper"

class ReceivedMail::AutomatedTest < ActiveSupport::TestCase
  test "person mail without automated signals is not automated" do
    assert_not automated?(from: "maya@example.test")
    assert_not automated?(from: "maya@example.test", headers: { "Auto-Submitted" => "no" })
    assert_not automated?(from: "maya@example.test", headers: { "Auto-Submitted" => "NO" })
    assert_not automated?(from: "maya@example.test", headers: { "Precedence" => "first-class" })
    assert_not automated?(from: "maya@example.test", headers: { "Return-Path" => "<maya@example.test>" })
    assert_not automated?(from: "maya@example.test", headers: { "X-Autoreply" => "  " })
    assert_not automated?(from: "noreplybot@example.test")
  end

  test "Auto-Submitted other than no, Precedence, auto-reply, and List-Id headers mark mail automated" do
    assert automated?(from: "maya@example.test", headers: { "Auto-Submitted" => "auto-replied" })
    assert automated?(from: "maya@example.test", headers: { "Auto-Submitted" => "auto-generated" })

    %w[ bulk Bulk junk list auto_reply ].each do |value|
      assert automated?(from: "maya@example.test", headers: { "Precedence" => value }), "Precedence: #{value} should be automated"
    end

    assert automated?(from: "maya@example.test", headers: { "X-Autoreply" => "yes" })
    assert automated?(from: "maya@example.test", headers: { "X-Autorespond" => "yes" })
    assert automated?(from: "maya@example.test", headers: { "List-Id" => "<news.example.test>" })
  end

  test "empty Return-Path, multipart/report bounces, and no-reply senders mark mail automated" do
    assert automated?(from: "maya@example.test", headers: { "Return-Path" => "<>" })
    assert automated?(from: "maya@example.test", headers: { "Return-Path" => "< >" })

    bounce = Mail.new do
      from "maya@example.test"
      to "agent@example.test"
      content_type "multipart/report; report-type=delivery-status"
      body "Delivery failed."
    end
    assert_predicate ReceivedMail.new(bounce, message_id: "bounce-1@example.test"), :automated?

    %w[
      noreply@example.test
      no-reply+alerts@example.test
      do-not-reply@example.test
      donotreply.team@example.test
      MAILER-DAEMON@example.test
      postmaster_bounce@example.test
    ].each do |sender|
      assert automated?(from: sender), "#{sender} should be automated"
    end
  end

  private
    def automated?(from:, headers: {})
      mail = Mail.new(from: from, to: "agent@example.test", subject: "Hello", body: "Hi.")
      headers.each { |name, value| mail.header[name] = value }
      ReceivedMail.new(mail, message_id: "m@example.test").automated?
    end
end
