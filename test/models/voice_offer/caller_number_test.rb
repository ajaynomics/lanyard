require "test_helper"

class VoiceOffer::CallerNumberTest < ActiveSupport::TestCase
  test "a single North American number has one canonical value" do
    {
      "4165550100" => :national, "(416) 555-0100" => :national, "416.555.0100" => :national,
      "14165550100" => :leading_one, "1 (416) 555-0100" => :leading_one,
      "+14165550100" => :e164, "+1 (416) 555-0100" => :e164
    }.each do |value, format|
      assert_equal VoiceOffer::CallerNumber.new(e164: "+14165550100", format:), VoiceOffer::CallerNumber.parse(value)
    end
  end

  test "ambiguous, malformed, foreign and non-string values are not numbers" do
    [ nil, 4165550100, "", "+4165550100", "+44 4165550100", "0114165550100", "call 416-555-0100",
      "416..555.0100", "4165550100 x1", "4165550100,4165550101", "416  555 0100", "(4165550100",
      "4161550100", "1165550100", "4165550100\n", "４１６５５５０１００" ].each do |value|
      assert_nil VoiceOffer::CallerNumber.parse(value)
    end
  end

  test "a From wraps precisely one supported SIP or TEL URI" do
    [ "sip:4165550100@host", '"Someone" <sips:+14165550100@127.0.0.1:5061;transport=tls>;tag=x',
      "<tel:1(416)555.0100>", "tel:+1-416-555-0100" ].each do |value|
      assert_equal "+14165550100", VoiceOffer::CallerNumber.from_header(value).e164
    end
    [ "4165550100", "<tel:4165550100>,<tel:4165550101>", "<sip:+14165550100@host>garbage",
      "<sip:+14165550100@..>", "<sip:+14165550100@host:99999>", "sip:+1 4165550100@host",
      "<sip:+14165550100@host?Privacy=id>", "tel:4165550100;ext=1", "<tel:4165550100>;privacy=id" ].each do |value|
      assert_nil VoiceOffer::CallerNumber.from_header(value)
    end
  end
end
