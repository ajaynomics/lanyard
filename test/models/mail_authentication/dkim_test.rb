require "test_helper"
require_relative "../../test_helpers/dkim_test_helper"

# Mail signed by an independent signer, dkimpy (test/fixtures/files/dkim/README),
# with a test-only key, so the verifier is checked against a real implementation
# and not only against this suite's own signer. DNS answers the fixture's key and
# DMARC record, and nothing else.
class MailAuthentication::DkimTest < ActiveSupport::TestCase
  include DkimTestHelper

  ASSISTANT = "assistant@agents.example"
  FIXTURES = Rails.root.join("test/fixtures/files/dkim")

  setup do
    answer_txt({ "fixture._domainkey.agents.example" => FIXTURES.join("fixture._domainkey.agents.example.txt").read.strip,
      "_dmarc.agents.example" => "v=DMARC1; p=none" })
  end

  teardown { restore_dns }

  %w[ relaxed simple ].each do |canon|
    test "dkimpy's #{canon}/#{canon} signature verifies, and fails with one body byte or the To changed" do
      assert verified?(fixture(canon))
      assert_not verified?(fixture(canon).sub("DKIM fixture.", "DKIM fixturE."))
      assert_not verified?(fixture(canon).sub("To: assistant@", "To: someone@"), addresses: [ ASSISTANT, "someone@agents.example" ])
    end
  end

  test "a body with its double space collapsed still verifies relaxed, never simple" do
    assert verified?(fixture("relaxed").sub("the  DKIM", "the DKIM"))
    assert_not verified?(fixture("simple").sub("the  DKIM", "the DKIM"))
  end

  test "a signature signed to this address proves nothing for another agent" do
    assert_not verified?(fixture("relaxed"), addresses: [ "someone@agents.example" ])
  end

  test "a DNS timeout or broken public key reports and returns false" do
    answer_txt({}, failing: true)
    timeout_report = assert_error_reported(RuntimeError) { assert_not verified?(fixture("relaxed")) }
    assert timeout_report.handled
    assert_includes timeout_report.error.message, "Resolv::ResolvTimeout"

    answer_txt({ "fixture._domainkey.agents.example" => "v=DKIM1; k=rsa; p=#{Base64.strict_encode64('not-a-key')}",
      "_dmarc.agents.example" => "v=DMARC1; p=none" })
    key_report = assert_error_reported(RuntimeError) { assert_not verified?(fixture("relaxed")) }
    assert key_report.handled
    assert_includes key_report.error.message, "OpenSSL::PKey::PKeyError"
    refute_includes key_report.error.message, "not-a-key"
  end

  test "an unexpected ArgumentError or NoMethodError in verification reports by class and returns false without leaking header text" do
    original_open = Resolv::DNS.method(:open)

    Resolv::DNS.define_singleton_method(:open) { |*| raise ArgumentError, "secret header From: alice@example.com" }
    arg_report = assert_error_reported(RuntimeError) { assert_not verified?(fixture("relaxed")) }
    assert arg_report.handled
    assert_includes arg_report.error.message, "ArgumentError"
    refute_includes arg_report.error.message, "secret header"

    Resolv::DNS.define_singleton_method(:open) { |*| raise NoMethodError, "secret header nil" }
    nomethod_report = assert_error_reported(RuntimeError) { assert_not verified?(fixture("relaxed")) }
    assert nomethod_report.handled
    assert_includes nomethod_report.error.message, "NoMethodError"
    refute_includes nomethod_report.error.message, "secret header"
  ensure
    Resolv::DNS.define_singleton_method(:open, original_open) if original_open
  end

  test "a UTF-8-tagged raw source with invalid bytes answers false instead of raising ArgumentError" do
    mail = Mail.new(fixture("relaxed").sub("DKIM fixture.", "DKIM \xFF fixture.".b))
    mail.raw_source.force_encoding(Encoding::UTF_8)
    assert_equal Encoding::UTF_8, mail.raw_source.encoding
    assert_not mail.raw_source.valid_encoding?

    assert_not MailAuthentication::Dkim.new(mail, addresses: [ ASSISTANT ]).verified?
  end

  private
    def fixture(canon) = FIXTURES.join("#{canon}.eml").binread
    def verified?(raw, addresses: [ ASSISTANT ]) = MailAuthentication::Dkim.new(Mail.new(raw), addresses:).verified?
end
