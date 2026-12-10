# Everything an eval scenario sends out, by channel: texts through voip.ms and
# mail through ActionMailer's test deliveries. Texts are recorded where each SMS
# part is handed to voip.ms (Voipms.send_part_tried, which Voipms.send_text
# calls for every part), one per SMS as its reader gets it. Nothing reaches the
# network.
#
#   include EvalOutbound
#   setup { record_outbound }
#   teardown { stop_recording_outbound }
#   assert_outbound sms: [ { to: "6475550123", body: /x\.test\/c\// } ], mail: [ { to: "jane@example.com" } ]
#
# assert_outbound checks the exact set: the same count, in order, each to its
# recipient and matching its body rule. Nothing else went out on either channel.
module EvalOutbound
  # One SMS as voip.ms was asked to send it.
  Text = Data.define(:to, :from, :body, :at)

  def record_outbound
    texts = @outbound_texts = []
    voipms = DurableAssistants::Voipms
    @outbound_originals = %i[ send_part_tried ].index_with { voipms.method(it) }
    voipms.define_singleton_method(:send_part_tried) do |from:, to:, body:, account: nil, tries: 1|
      texts << Text.new(to:, from:, body:, at: Time.current)
      texts.size
    end
    ActionMailer::Base.deliveries.clear
  end

  def stop_recording_outbound
    @outbound_originals&.each { |name, original| DurableAssistants::Voipms.define_singleton_method(name, original) }
    @outbound_originals = nil
  end

  # The texts sent so far, in order.
  def sent_texts = @outbound_texts.dup

  # The mail sent so far, in order.
  def sent_mail = ActionMailer::Base.deliveries.dup

  # Asserts the exact outbound set. Each expected text is { to:, body: }, and
  # each expected mail is { to:, from:, subject:, body: }. A rule is a String
  # (equal), a Regexp (matches), or a Proc (truthy for the value). A key left
  # out isn't checked.
  def assert_outbound(sms: [], mail: [])
    assert_equal sms.size, sent_texts.size, "texts sent: #{sent_texts.map { [ it.to, it.body ] }.inspect}"
    sms.zip(sent_texts).each.with_index(1) do |(rule, text), index|
      rule.each { |key, expected| assert_outbound_rule expected, text.public_send(key), "text #{index} #{key}" }
    end
    assert_equal mail.size, sent_mail.size, "mail sent: #{sent_mail.map { [ it.to, it.subject ] }.inspect}"
    mail.zip(sent_mail).each.with_index(1) do |(rule, message), index|
      rule.each { |key, expected| assert_outbound_rule expected, outbound_mail_field(message, key), "mail #{index} #{key}" }
    end
  end

  private
    def outbound_mail_field(message, key)
      case key
      when :to, :from then Array(message.public_send(key)).join(", ")
      when :body then (message.text_part || message).body.to_s
      else message.public_send(key)
      end
    end

    def assert_outbound_rule(expected, actual, what)
      case expected
      when Regexp then assert_match expected, actual.to_s, what
      when Proc then assert expected.call(actual), "#{what}: #{actual.inspect}"
      else assert_equal expected, actual, what
      end
    end
end
