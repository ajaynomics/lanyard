require "test_helper"

# Mail waits 5 seconds for a server's answer unless told otherwise, too short for one that looks over a big message. So
# every way of sending email names the limits all of them share (DurableAssistants::Email::SMTP_LIMITS). A new way fails
# here until it does: a hash of a mail server's settings without them, or mail sent round Action Mailer's settings.
class SmtpLimitsTest < ActiveSupport::TestCase
  LIMITS = /\A\*\*(?:DurableAssistants::Email::)?SMTP_LIMITS\z/
  # Where mail's settings may come from, besides the hashes checked below.
  OPTIONS = /\A(?:(?:own|domain|agent\.workspace\.mail_domain)&\.delivery_options(?: \|\| )?)+\z/

  test "every mail server's settings in app/, lib/ and config/ take the shared limits" do
    found = sources.flat_map { |file, tree| settings_hashes(tree).map { [ file, limited?(it) ] } }

    assert_equal [ [ "app/models/agent/mail_account.rb", true ], [ "app/models/workspace/mail_domain.rb", true ],
      [ "lib/durable_assistants/email.rb", true ] ], found.sort
  end

  test "no mail goes round those settings" do
    assert_equal({ "config/environments/production.rb" => %w[ delivery_method= smtp_settings= ],
      "config/environments/test.rb" => %w[ delivery_method= ] }, sources.transform_values { ways_round(it) }.reject { |_, calls| calls.empty? })

    named = sources.values.flat_map { |tree| nodes(tree, Prism::AssocNode).select { it.key.slice == "delivery_method_options:" }.map { it.value.slice } }
    assert_operator named.size, :>=, 8, "the scan has stopped seeing delivery_method_options:"
    assert_empty named.grep_v(OPTIONS)

    Rails.application.eager_load!
    ours = ActionMailer::Base.descendants.select { it.name && Object.const_source_location(it.name)&.first.to_s.start_with?(Rails.root.join("app").to_s) }
    assert_includes ours, AgentMailer
    assert ours.all? { it <= ApplicationMailer }
  end

  test "a new way without the limits is seen" do
    without = "{ address: host, port: 587, user_name: name, password: secret }"
    limits = "**DurableAssistants::Email::SMTP_LIMITS"
    assert_equal [ false ], settings_hashes(parse("def way = #{without}")).map { limited?(it) }
    assert_equal [ false ], settings_hashes(parse("way(address: host, authentication: :plain)")).map { limited?(it) }
    assert_equal [ true ], settings_hashes(parse("def way = #{without.sub(" }", ", #{limits} }")}")).map { limited?(it) }
    # A limit of its own would undo a shared one.
    assert_equal [ false ], settings_hashes(parse("def way = { #{limits}, address: host, port: 587, read_timeout: 5 }")).map { limited?(it) }
    assert_equal %w[ Mail::SMTP.new Net::SMTP.start deliver! ], ways_round(parse("Net::SMTP.start(host); Mail::SMTP.new({}).deliver!(mail)"))
    assert_no_match OPTIONS, "{ address: host }"
  end

  private
    def parse(source) = Prism.parse(source).value

    def sources
      @sources ||= Rails.root.glob("{app,lib,config}/**/*.rb").sort.to_h { [ it.relative_path_from(Rails.root).to_s, parse(it.read) ] }
    end

    def nodes(node, *kinds) = (kinds.any? { node.is_a?(it) } ? [ node ] : []) + node.compact_child_nodes.flat_map { nodes(it, *kinds) }

    # A server's address with its port, or how to sign in there: Mail::SMTP's own names for its settings.
    def settings_hashes(tree)
      nodes(tree, Prism::HashNode, Prism::KeywordHashNode).select do |hash|
        keys = hash.elements.grep(Prism::AssocNode).map { it.key.slice.delete_suffix(":") }
        keys.include?("address") && keys.intersect?(%w[ port authentication ])
      end
    end

    def limited?(hash)
      hash.elements.any? { it.slice.match?(LIMITS) } && hash.elements.grep(Prism::AssocNode).none? { it.key.slice.in?(%w[ open_timeout: read_timeout: ]) }
    end

    def ways_round(tree)
      nodes(tree, Prism::CallNode).filter_map do |call|
        whole = "#{call.receiver&.slice}.#{call.name}"
        if whole.match?(/\A(?:Net::SMTP|Mail::SMTP|Mail::SMTPConnection)\.(?:new|start)\z/) || whole == "Mail.deliver" then whole
        elsif call.name.in?(%i[ smtp_settings= delivery_method= add_delivery_method ]) then call.name.to_s
        elsif call.name == :deliver! && call.receiver&.slice.to_s.match?(/mail/i) then "deliver!"
        end
      end.sort
    end
end
