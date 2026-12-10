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

  private
    def fixture(canon) = FIXTURES.join("#{canon}.eml").binread
    def verified?(raw, addresses: [ ASSISTANT ]) = MailAuthentication::Dkim.new(Mail.new(raw), addresses:).verified?
end
