require "test_helper"
require_relative "../test_helpers/push_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A new self-serve agent whose pool has no number left gets one ordered: near
# the person, picked at random, with texts on. It spends money, so it is off
# until switched on and capped each month. voip.ms is a stand-in here; nothing
# reaches the network.
class PhoneNumberOrderTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include PushTestHelper
  include VoipmsTestHelper

  # voip.ms as the order sees it: the answers it gives, and what it was asked.
  class FakeVoipms
    attr_reader :calls, :sms_callbacks
    attr_accessor :rate_centers, :numbers, :searches, :refused, :refuse_order, :refuse_sms, :held, :held_fails, :time_out_order, :on_search

    def initialize
      @calls = []
      @sms_callbacks = {}
      @rate_centers = {}
      @numbers = {}
      @searches = {}
      @refused = []
      @held = []
    end

    # The account's numbers (getDIDsInfo); an order adds its number, as voip.ms would.
    def account_numbers
      @calls << [ :account_numbers ]
      raise DurableAssistants::Voipms::Error.new("voip.ms could not be reached", reason: :unreachable) if held_fails
      @held.dup
    end

    def configured? = true

    def rate_centers_in(country:, region:)
      @calls << [ :rate_centers_in, country, region ]
      @rate_centers.fetch([ country, region ], [])
    end

    def numbers_in(country:, region:, rate_center: nil)
      @calls << [ :numbers_in, country, region, rate_center ]
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; invalid_query)", reason: :refused) if @refused.include?([ country, region ])
      @numbers.fetch([ country, region, rate_center ], [])
    end

    def search_numbers(country:, starting:)
      @calls << [ :search_numbers, country, starting ]
      on_search&.call
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; invalid_query)", reason: :refused) if @refused.include?([ country, starting ])
      @searches.fetch([ country, starting ], [])
    end

    def order_number(number, routing:, pop:)
      @calls << [ :order_number, number, routing, pop ]
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; non_sufficient_funds)", reason: :refused) if refuse_order
      @held << number
      raise DurableAssistants::Voipms::Error.new("voip.ms timed out waiting for a response", reason: :timeout) if time_out_order
      number
    end

    def enable_sms(number, callback: nil)
      @calls << [ :enable_sms, number ]
      @sms_callbacks[number] = callback
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; invalid_did)", reason: :refused) if refuse_sms
    end

    def ordered = @calls.select { it.first == :order_number }.map(&:second)
  end

  setup do
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com")
    @workspace = @owner.personal_workspace
    @workspace.update!(self_serve: true)
    # Signed up with a mobile given (Agent#ready_for_number?), as each self-serve person here is.
    ApprovalPhone.hold(@owner, "6045550199", agent: User.create!(oidc_sub: "holder", email: "holder@example.com").start_agent("Holder"), text_consent: true)
    @voipms = FakeVoipms.new
  end

  test "ordering is off by default and nothing is asked of voip.ms" do
    assert_not PhoneNumberOrder.on?
    assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { assert_nil @owner.start_agent("Scout").phone_number }
  end

  test "switched on, an agent the pool cannot number is ordered one, with the place the request came from" do
    ordering_on do
      agent = nil
      Current.set(place: toronto) do
        assert_enqueued_with(job: PhoneNumberOrderJob, args: ->(args) { args == [ agent, { country: "CA", region: "ON", city: "Toronto" } ] }) do
          agent = @owner.start_agent("Scout")
        end
      end
      assert_nil agent.phone_number
    end
  end

  test "a number from the pool comes first; nothing is ordered" do
    ordering_on do
      with_setting(:voipms, :pool, [ "2125550100" ]) do
        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { assert_equal "2125550100", @owner.start_agent("Scout").phone_number }
      end
    end
  end

  test "any new agent with no number is ordered one, not only a self-serve one; with ordering off, none is" do
    listed = User.create!(oidc_sub: "listed", email: "listed@example.com")
    refute listed.personal_workspace.self_serve?, "a listed or invited person, not a self-serve one"

    assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { listed.start_agent("Before") }
    ordering_on do
      agent = nil
      assert_enqueued_jobs(1, only: PhoneNumberOrderJob) { agent = listed.start_agent("Existing") }
      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ agent, nil ])
    end
  end

  test "a self-serve agent the pool numbers is ordered nothing, and one it can't is ordered one only once" do
    ordering_on do
      with_setting(:voipms, :pool, [ "2125550100" ]) do
        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { @owner.start_agent("Pooled") }
        assert_enqueued_jobs(1, only: PhoneNumberOrderJob) { @owner.start_agent("Unpooled") }
      end
    end
  end

  test "an ordered number that lands while her code is held texts the code from it, though /setup was never opened" do
    install_voipms_settings
    texts = stub_voipms
    agent = unnumbered_agent
    ApprovalPhone.hold(@owner, "6045550199", agent: agent, text_consent: true)
    @voipms.rate_centers[[ "CA", "ON" ]] = [ "Toronto" ]
    @voipms.numbers[[ "CA", "ON", "Toronto" ]] = [ number("4165550100") ]

    perform_enqueued_jobs(only: ApprovalPhoneCodeJob) { ordering_on { order(agent, toronto) } }
    phone = @owner.reload.approval_phone
    assert_equal "4165550100", agent.reload.phone_number
    assert_not phone.held?
    assert_equal [ [ "4165550100", "6045550199", phone.code_text ] ],
      texts.select { it["method"] == "sendSMS" }.map { it.values_at("did", "dst", "message") }
    assert_no_enqueued_jobs(only: ApprovalPhoneCodeJob) { phone.text_held_code(agent) }
  ensure
    remove_voipms_settings
  end

  test "it looks in the person's own rate centre first, picks one there at random, orders it with texts on and gives it to the agent" do
    agent = unnumbered_agent
    @voipms.rate_centers[[ "CA", "ON" ]] = [ "Oshawa", "Toronto" ]
    @voipms.numbers[[ "CA", "ON", "Toronto" ]] = [ number("4165550100"), number("4165550101"), number("4165550102") ]
    @voipms.searches[[ "CA", "647" ]] = [ number("6475550100") ]

    ordering_on { order(agent, toronto, random: Random.new(3)) }

    picked = [ "4165550100", "4165550101", "4165550102" ].sample(random: Random.new(3))
    assert_equal [ picked ], @voipms.ordered
    assert_includes @voipms.calls, [ :order_number, picked, "account:100001_agents", "16" ]
    assert_includes @voipms.calls, [ :enable_sms, picked ]
    assert_equal picked, agent.reload.phone_number
    assert_equal [ [ picked, "ordered" ] ], PhoneNumberOrder.where(agent:).pluck(:number, :state)
  end

  # So a number ordered today answers an approval text: voip.ms asks the
  # install's text callback (TextWebhooksController) for each text it gets.
  test "an ordered number's texts call back to the install, by its own token, when it has one" do
    @voipms.numbers[[ "CA", "ON", "Toronto" ]] = [ number("4165550100") ]
    @voipms.rate_centers[[ "CA", "ON" ]] = [ "Toronto" ]

    with_setting(:app, :url, "https://agents.example.test") do
      with_setting(:voipms, :sms_token, "t" * 32) { ordering_on { order(unnumbered_agent("Texted"), toronto) } }
    end

    assert_equal "https://agents.example.test/sms/#{"t" * 32}?id={ID}&from={FROM}&to={TO}&message={MESSAGE}", @voipms.sms_callbacks["4165550100"]
  end

  test "an ordered number has no text callback without a long enough token, or without the install's address" do
    @voipms.rate_centers[[ "CA", "ON" ]] = [ "Toronto" ]
    @voipms.numbers[[ "CA", "ON", "Toronto" ]] = [ number("4165550100"), number("4165550101"), number("4165550102") ]

    with_setting(:app, :url, "https://agents.example.test") do
      with_setting(:voipms, :sms_token, nil) { ordering_on { order(unnumbered_agent("No token"), toronto, random: Random.new(1)) } }
      with_setting(:voipms, :sms_token, "t" * 31) { ordering_on { order(unnumbered_agent("Short token"), toronto, random: Random.new(1)) } }
    end
    with_setting(:app, :url, "") do
      with_setting(:voipms, :sms_token, "t" * 32) { ordering_on { order(unnumbered_agent("No address"), toronto, random: Random.new(1)) } }
    end

    assert_equal 3, @voipms.sms_callbacks.size
    assert_equal [ nil ], @voipms.sms_callbacks.values.uniq
  end

  test "the rate centre is matched whatever its case; numbers without texts are passed over" do
    agent = unnumbered_agent
    @voipms.rate_centers[[ "CA", "ON" ]] = [ "TORONTO" ]
    @voipms.numbers[[ "CA", "ON", "TORONTO" ]] = [ number("4165550100", sms: "0"), number("4165550101") ]

    ordering_on { order(agent, toronto) }

    assert_equal [ "4165550101" ], @voipms.ordered
  end

  test "each time zone is given its Canadian city's numbers first" do
    {
      "Pacific Time (US & Canada)" => "604", "Alaska" => "604", "Hawaii" => "604", "America/Vancouver" => "604",
      "Mountain Time (US & Canada)" => "403", "Arizona" => "403", "America/Edmonton" => "403",
      "Central Time (US & Canada)" => "204", "America/Winnipeg" => "204", "Saskatchewan" => "306",
      "Eastern Time (US & Canada)" => "647", "America/Toronto" => "647",
      "Atlantic Time (Canada)" => "902", "Newfoundland" => "709"
    }.each do |zone, area_code|
      place = PhoneNumberOrder::Place.from_time_zone(zone)
      assert_equal [ "CA", area_code ], [ place.country, place.area_codes.first ], zone
    end
    assert_nil PhoneNumberOrder::Place.from_time_zone("London")
    assert_nil PhoneNumberOrder::Place.from_time_zone(nil)
  end

  # A zone keeping its region's clock all year, daylight saving included, is said by the region, Saskatchewan's too; one
  # that doesn't (Yukon, Creston, Phoenix, Atikokan) by its city, as the region's name would be wrong half the year.
  test "a zone is said in words: its region's name, or else its city's" do
    {
      "America/Vancouver" => "Pacific time", "America/Los_Angeles" => "Pacific time",
      "America/Edmonton" => "Mountain time", "America/Yellowknife" => "Mountain time", "America/Inuvik" => "Mountain time",
      "America/Cambridge_Bay" => "Mountain time", "America/Denver" => "Mountain time", "America/Boise" => "Mountain time",
      "America/Winnipeg" => "Central time", "America/Rankin_Inlet" => "Central time", "America/Resolute" => "Central time",
      "America/Rainy_River" => "Central time", "America/Chicago" => "Central time",
      "America/Toronto" => "Eastern time", "America/Montreal" => "Eastern time", "America/Iqaluit" => "Eastern time",
      "America/Pangnirtung" => "Eastern time", "America/Nipigon" => "Eastern time", "America/Thunder_Bay" => "Eastern time",
      "America/New_York" => "Eastern time", "America/Detroit" => "Eastern time",
      "America/Halifax" => "Atlantic time", "America/Glace_Bay" => "Atlantic time", "America/Moncton" => "Atlantic time",
      "America/Goose_Bay" => "Atlantic time", "America/St_Johns" => "Newfoundland time",
      "America/Regina" => "Saskatchewan time", "America/Swift_Current" => "Saskatchewan time", "America/Whitehorse" => "Whitehorse time",
      "America/Dawson" => "Dawson time", "America/Creston" => "Creston time", "America/Dawson_Creek" => "Dawson Creek time",
      "America/Fort_Nelson" => "Fort Nelson time", "America/Atikokan" => "Atikokan time", "America/Phoenix" => "Phoenix time",
      "Europe/Lisbon" => "Lisbon time", "America/Argentina/Buenos_Aires" => "Buenos Aires time"
    }.each do |zone, words|
      assert_equal words, PhoneNumberOrder::Place.zone_words(zone), zone
    end
  end

  # The person's cell is a 604 (setup).
  test "a spare in the province of the person's cell is given first, though an older one is elsewhere" do
    PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    PhoneNumberOrder.create!(number: "7785550101", state: "spare")

    here { ordering_on { assert unnumbered_agent.take_spare_number } }

    assert_equal "7785550101", @owner.made_agents.find_by!(name: "Scout").phone_number
  end

  test "a spare with the cell's own area code is given before an older one elsewhere in its province" do
    PhoneNumberOrder.create!(number: "7785550101", state: "spare")
    PhoneNumberOrder.create!(number: "6045550102", state: "spare")

    here { ordering_on { assert unnumbered_agent.take_spare_number } }

    assert_equal "6045550102", @owner.made_agents.find_by!(name: "Scout").phone_number
  end

  # Deleting an agent gives its number back to the pool, and the person's mobile, confirmed through it, is asked for
  # again on the next agent: the approval phone names the agent whose number texted it.
  test "an agent deleted with an approval phone goes, and so does that phone" do
    agent = unnumbered_agent
    phone = @owner.approval_phone
    phone.update!(agent: agent, confirmed_at: Time.current)

    agent.destroy!

    assert_not Agent.exists?(agent.id)
    assert_not ApprovalPhone.exists?(phone.id)
  end

  test "an agent deleted puts the number it was given back as a spare, and the next agent is given it" do
    PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    agent = unnumbered_agent
    here { ordering_on { assert agent.take_spare_number } }

    agent.destroy!

    assert_equal [ [ nil, "6045550101", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
    here { ordering_on { assert unnumbered_agent("Wren").take_spare_number } }
    assert_equal "6045550101", @owner.made_agents.find_by!(name: "Wren").phone_number
  end

  # Core #1731: the order still named the first agent, so deleting it offered a number in use to the next sign-up.
  test "an agent deleted leaves its ordered number with the agent who has it now, and it is a spare once that one goes" do
    PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    first, second = unnumbered_agent, unnumbered_agent("Pip")
    here { ordering_on { assert first.take_spare_number } }
    first.update_column(:phone_number, nil) # as an admin moves it, by its settings
    second.update_column(:phone_number, "6045550101")

    first.destroy!
    assert_equal [ [ nil, "6045550101", "ordered" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
    assert_equal "6045550101", second.reload.phone_number

    second.destroy!
    assert_equal [ [ nil, "6045550101", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
  end

  test "a number whose order names no one is a spare again when the agent who has it is given another" do
    PhoneNumberOrder.create!(number: "6045550101", state: "ordered")
    agent = unnumbered_agent
    agent.update_column(:phone_number, "6045550101")
    agent.workspace.update_column(:self_serve, false) # an admin types it in, which a self-serve workspace refuses

    agent.reload.update!(phone_number: "6045550102")

    assert_equal [ "6045550101" ], PhoneNumberOrder.spare.map(&:number)
  end

  # The row made for its STOPs names no one either, but was never an order (keep_stops).
  test "a number typed in by hand and never ordered is no spare when its agent is given another, though somebody stopped it" do
    agent = unnumbered_agent
    agent.update_columns(phone_number: "6045550101", texts_stopped: [ "4165550188" ])
    agent.workspace.update_column(:self_serve, false)

    agent.reload.update!(phone_number: "6045550102")

    assert_equal [ [ "6045550101", "released", [ "4165550188" ] ] ], PhoneNumberOrder.pluck(:number, :state, :texts_stopped)
    assert_empty PhoneNumberOrder.spare
  end

  test "an agent whose own order it is keeps its order when it is given another number, and the pool doesn't offer it" do
    PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    agent = unnumbered_agent
    here { ordering_on { assert agent.take_spare_number } }
    agent.workspace.update_column(:self_serve, false)

    agent.reload.update!(phone_number: "6045550102")

    assert_equal [ [ agent.id, "6045550101", "ordered" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
  end

  test "a spare another agent has already is passed over, and the sign-up is given the next" do
    PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    unnumbered_agent("Pip").update_column(:phone_number, "6045550101")

    here { ordering_on { assert unnumbered_agent.take_spare_number } }

    assert_equal "4165550100", @owner.made_agents.find_by!(name: "Scout").phone_number
    assert_equal "6045550101", @owner.made_agents.find_by!(name: "Pip").phone_number
    assert_not PhoneNumberOrder.spare_with("6045550101"), "nor is it offered again"
  end

  # Saved by hand before a number typed in brought its list with it (#1730).
  test "a spare in use hands who texted it STOP to the agent who has it, at a sign-up and at a refill, and its row stays" do
    { "6045550101" => -> { unnumbered_agent.take_spare_number }, "6045550102" => -> { refill } }.each do |number, passes|
      row = PhoneNumberOrder.create!(number:, state: "spare", texts_stopped: [ "4165550188" ])
      PhoneNumberOrder.create!(number: number.sub("604", "416"), state: "spare")
      pip = unnumbered_agent("Pip #{number.last}")
      pip.update_columns(phone_number: number, texts_stopped: [ "4165550177" ])

      here { ordering_on { passes.call } }

      assert_equal %w[ 4165550177 4165550188 ], pip.reload.texts_stopped.sort
      assert_equal [ "ordered", [] ], row.reload.then { [ it.state, it.texts_stopped ] }
    end
  end

  test "with its only spare in use, the pool buys another" do
    PhoneNumberOrder.create!(number: "6045550101", state: "spare")
    unnumbered_agent("Pip").update_column(:phone_number, "6045550101")
    @voipms.held << "6045550101"
    everywhere(number("4165550100"))

    here { ordering_on { refill } }

    assert_equal [ "4165550100" ], @voipms.ordered
    assert_equal [ "4165550100" ], PhoneNumberOrder.spare.map(&:number)
  end

  test "with no spare in the cell's province, the oldest spare is given, as before" do
    PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    PhoneNumberOrder.create!(number: "6475550101", state: "spare")

    here { ordering_on { assert unnumbered_agent.take_spare_number } }

    assert_equal "4165550100", @owner.made_agents.find_by!(name: "Scout").phone_number
  end

  test "a Canadian's own province comes first, then their zone's city: Montreal before Toronto in Quebec" do
    assert_equal %w[ 514 438 647 437 416 ], PhoneNumberOrder::Place.new(region: "QC").area_codes.first(5)
    assert_equal %w[ 306 639 204 431 ], PhoneNumberOrder::Place.new(region: "SK").area_codes.first(4)
  end

  test "with nothing free in its zone, the nearer zones are next, then the rest of Canada, six area codes at most" do
    assert_equal %w[ 604 778 236 403 587 780 ], PhoneNumberOrder::Place.from_time_zone("Pacific Time (US & Canada)").area_codes
    assert_equal %w[ 647 437 416 204 431 902 ], PhoneNumberOrder::Place.new.area_codes, "no province: Toronto's zone, then west first of two as near"
    assert_equal %w[ 709 902 782 647 437 416 ], PhoneNumberOrder::Place.from_mobile("7095550123").area_codes

    agent = unnumbered_agent
    @voipms.searches[[ "CA", "403" ]] = [ number("4035550100") ]
    ordering_on { order(agent, PhoneNumberOrder::Place.from_time_zone("Pacific Time (US & Canada)")) }

    assert_equal %w[ 604 778 236 403 ], @voipms.calls.select { it.first == :search_numbers }.map(&:third)
    assert_equal "4035550100", agent.reload.phone_number
  end

  test "an area code voip.ms refuses, or has nothing free in, counts as none, and is logged: the search goes on" do
    agent = unnumbered_agent
    @voipms.refused << [ "CA", "647" ]
    @voipms.searches[[ "CA", "416" ]] = [ number("4165550100") ]

    log = capture_log { ordering_on { order(agent, nil) } }

    assert_equal %w[ 647 437 416 ], @voipms.calls.select { it.first == :search_numbers }.map(&:third)
    assert_equal "4165550100", agent.reload.phone_number
    assert_match(/area code 647: .*invalid_query.*looking elsewhere/, log)
  end

  test "without the request's place, the time zone the browser gave says where the person is" do
    agent = unnumbered_agent
    @owner.take_time_zone("America/Los_Angeles")
    @voipms.searches[[ "CA", "604" ]] = [ number("6045550100") ]

    ordering_on { order(agent, nil) }

    assert_equal [ :search_numbers, "CA", "604" ], @voipms.calls.first
    assert_equal "6045550100", agent.reload.phone_number
  end

  test "an agent still on the starter's own zone, with none from the browser, is not placed by it: Toronto first" do
    agent = unnumbered_agent
    assert_equal "Pacific Time (US & Canada)", agent.time_zone, "the starter's own zone"
    @voipms.searches[[ "CA", "647" ]] = [ number("6475550100") ]

    ordering_on { order(agent, nil) }

    assert_equal [ :search_numbers, "CA", "647" ], @voipms.calls.first
    assert_equal "6475550100", agent.reload.phone_number
  end

  test "a place outside Canada, from a job queued before, is set aside for the person's time zone" do
    agent = unnumbered_agent
    @owner.take_time_zone("America/Chicago")
    @voipms.searches[[ "CA", "204" ]] = [ number("2045550100") ]

    ordering_on { order(agent, PhoneNumberOrder::Place.new(country: "US", region: "CA", city: "San Francisco")) }

    assert_equal [ :search_numbers, "CA", "204" ], @voipms.calls.first
    assert_equal "2045550100", agent.reload.phone_number
  end

  test "through the real client, a number is searched for by area code, then ordered with texts on" do
    agent = unnumbered_agent
    install_voipms_settings
    forms = stub_voipms do |form|
      case form["method"]
      when "searchDIDsCAN" then { status: "success", dids: [ { did: "6475550100", sms: "1" } ] }
      when "getDIDsInfo" then { status: "success", dids: [] }
      else { status: "success" }
      end
    end

    ordering_on { PhoneNumberOrder.for(agent, PhoneNumberOrder::Place.from_mobile("6475550123")) }

    assert_equal "6475550100", agent.reload.phone_number
    assert_equal %w[ searchDIDsCAN getDIDsInfo orderDID setSMS ], forms.map { it["method"] }
    assert_equal %w[ starts 647 ], forms.first.values_at("type", "query")
  ensure
    remove_voipms_settings
  end

  test "through the real client, a refusal is failed and a lost answer unknown, each logged" do
    agent, other = unnumbered_agent("Scout"), unnumbered_agent("Pip")
    place = PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: nil)
    install_voipms_settings
    stub_request(:post, /voip\.ms/).to_return do |request|
      case voipms_form(request)["method"]
      when "searchDIDsCAN" then { body: { status: "success", dids: [ { did: "4165550100", sms: "1" }, { did: "4165550101", sms: "1" } ] }.to_json }
      when "getDIDsInfo" then { body: { status: "success", dids: [] }.to_json }
      when "orderDID" then @lost ? raise(Net::ReadTimeout) : { body: { status: "non_sufficient_funds" }.to_json }
      end
    end

    log = capture_log do
      ordering_on do
        PhoneNumberOrder.for(agent, place)
        @lost = true
        PhoneNumberOrder.for(other, place)
      end
    end

    assert_equal "failed", PhoneNumberOrder.find_by!(agent:).state
    assert_equal "unknown", PhoneNumberOrder.find_by!(agent: other).state
    assert_nil agent.reload.phone_number
    assert_nil other.reload.phone_number
    assert_match(/non_sufficient_funds.*voip.ms refused it/, log)
    assert_match(/timed out waiting for a response.*check the voip.ms account/, log)
  ensure
    remove_voipms_settings
  end

  test "a number some agent already has is never ordered" do
    other = User.create!(oidc_sub: "existing", email: "existing@example.com").start_agent("Existing")
    other.update!(phone_number: "4165550100")
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100"), number("4165550101") ]

    ordering_on { order(agent, PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: nil)) }

    assert_equal [ "4165550101" ], @voipms.ordered
  end

  test "a refused order breaks nothing: the agent has no number, and it is logged" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100") ]
    @voipms.refuse_order = true

    log = capture_log { ordering_on { order(agent, PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: nil)) } }

    assert_nil agent.reload.phone_number
    assert_equal "failed", PhoneNumberOrder.find_by!(agent:).state
    assert_match(/no phone number was ordered.*non_sufficient_funds/, log)
  end

  test "a number bought whose texts could not be turned on stays unknown, is not assigned, reports to Rails.error, and raises" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100") ]
    @voipms.refuse_sms = true

    log = capture_log do
      ordering_on do
        assert_error_reported(DurableAssistants::Voipms::Error) do
          assert_raises(DurableAssistants::Voipms::Error) { order(agent, ontario) }
        end
      end
    end

    assert_nil agent.reload.phone_number
    order_record = PhoneNumberOrder.find_by!(agent: agent) # tenancy-ok: verifies order state after failed enable_sms
    assert_predicate order_record, :unknown?
    assert_match(/texts are not on/, log)
  end

  test "with no number to be had, the agent stays without one and it is logged" do
    agent = unnumbered_agent

    log = capture_log { ordering_on { order(agent, toronto) } }

    assert_empty @voipms.ordered
    assert_equal %w[ 647 437 416 204 431 902 ], @voipms.calls.select { it.first == :search_numbers }.map(&:third), "six area codes, no more"
    assert_nil agent.reload.phone_number
    assert_match(/no number was found/, log)
  end

  test "the cap counts the numbers ordering holds on the account, whenever they were ordered" do
    earlier, again, third = unnumbered_agent("Scout"), unnumbered_agent("Pip"), unnumbered_agent("Wren")
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100"), number("4165550101"), number("4165550102") ]

    ordering_on(cap: 2) do
      order(earlier, ontario)
      order(again, ontario)
      travel 2.months
      log = capture_log { order(third, ontario) }
      assert_equal 2, @voipms.ordered.size, "two held from earlier months: no order"
      assert_match(/cap of 2/, log)

      @voipms.held.delete(earlier.reload.phone_number) # released by hand on voip.ms
      order(third, ontario)
      assert_equal 3, @voipms.ordered.size, "one released: one order"
    end
  end

  test "a failed order never counts; an unknown one counts only while the account has its number" do
    agents = %w[ Scout Pip Wren Ash ].map { unnumbered_agent(it) }
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100"), number("4165550101"), number("4165550102"), number("4165550103") ]

    ordering_on(cap: 1) do
      PhoneNumberOrder.create!(agent: agents[0], number: "4165550190", state: "failed")
      @voipms.held << "4165550190" # a refusal's number on the account still isn't one ordering holds
      PhoneNumberOrder.create!(agent: agents[1], number: "4165550191", state: "unknown", created_at: 2.days.ago)
      order(agents[2], ontario)
      assert_equal 1, @voipms.ordered.size, "an unknown order the account doesn't have doesn't count"

      travel 1.day + 1.second
      @voipms.held.clear
      @voipms.held << "4165550191"
      order(agents[3], ontario)
      assert_equal 1, @voipms.ordered.size, "an unknown order the account has counts"
    end
  end

  test "an order made in the last day counts though the account doesn't list it yet" do
    agents = %w[ Scout Pip Wren ].map { unnumbered_agent(it) }
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100") ]

    ordering_on(cap: 2) do
      PhoneNumberOrder.create!(agent: agents[0], number: "4165550190", state: "unknown", created_at: 1.hour.ago)
      PhoneNumberOrder.create!(agent: agents[1], number: "4165550191", state: "ordered", created_at: 1.hour.ago)
      log = capture_log { order(agents[2], ontario) }

      assert_empty @voipms.ordered, "neither is on the account yet, and both count"
      assert_match(/cap of 2/, log)

      travel 1.day + 1.second
      order(agents[2], ontario)
      assert_equal 1, @voipms.ordered.size, "a day on, only what the account lists counts"
    end
  end

  test "when the account's numbers can't be read, nothing is ordered" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100") ]
    @voipms.held_fails = true

    log = ordering_on { capture_log { order(agent, ontario) } }

    assert_empty @voipms.ordered
    assert_nil agent.reload.phone_number
    assert_match(/could not read the voip.ms account's numbers/, log)
  end

  test "when reading the account's numbers fails, Rails.error is reported and the owner is told" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100") ]
    @voipms.held_fails = true

    with_push_for_owner do
      ordering_on do
        assert_error_reported(DurableAssistants::Voipms::Error) { order(agent, ontario) }
      end
    end

    assert_nil agent.reload.phone_number
    assert_owner_push_notice(agent)
  end

  test "when every search call fails with voip.ms errors, Rails.error is reported and the owner is told" do
    agent = unnumbered_agent
    PhoneNumberOrder::Place::SEARCHED.values.flatten.each { @voipms.refused << [ "CA", it ] }

    with_push_for_owner do
      ordering_on do
        assert_error_reported(DurableAssistants::Voipms::Error) { order(agent, toronto) }
      end
    end

    assert_empty @voipms.ordered
    assert_nil agent.reload.phone_number
    assert_owner_push_notice(agent)
  end

  test "an agent is ordered at most one number, however often the job runs" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("4165550100"), number("4165550101") ]
    @voipms.refuse_order = true

    ordering_on do
      2.times { order(agent, PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: nil)) }
    end

    assert_equal 1, @voipms.ordered.size
  end

  test "two jobs at once buy one number for an agent: the second, past its check while the first bought, buys none" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("6475550100"), number("6475550101") ]

    # The first job runs whole while the second is still searching.
    raced = false
    @voipms.on_search = -> do
      next if raced
      raced = true
      order(agent, ontario)
    end
    log = capture_log { ordering_on { order(agent, ontario) } }

    assert raced
    assert_equal 1, @voipms.ordered.size
    assert_equal [ [ agent.id, "ordered" ] ], PhoneNumberOrder.pluck(:agent_id, :state)
    assert_equal @voipms.ordered.first, agent.reload.phone_number
    assert_match "Agent #{agent.id}: no phone number was ordered; it has one already", log
  end

  test "a person still signing up is asked for their mobile first, so their agent's order waits for it; later agents' don't" do
    freeze_time
    ordering_on do
      Current.set(place: toronto) { @owner.start_agent("Scout") }
      @owner.update!(username: "scout")
      Current.set(place: toronto) { @owner.start_agent("Later") }
    end

    at = enqueued_jobs.select { it[:job] == PhoneNumberOrderJob }.map { it[:at].to_f }
    assert_equal 2, at.size
    assert_in_delta PhoneNumberOrder::MOBILE_WAIT.from_now.to_f, at.first, 1
    assert_in_delta Time.current.to_f, at.second, 1
  end

  test "a mobile's area code places its agent's number: a Canadian one in its province, any other not at all" do
    assert_equal PhoneNumberOrder::Place.new(country: "CA", region: "BC", area_code: "604"), PhoneNumberOrder::Place.from_mobile("6045550199")
    assert_equal PhoneNumberOrder::Place.new(country: "CA", region: "ON", area_code: "416"), PhoneNumberOrder::Place.from_mobile("4165550199")
    assert_nil PhoneNumberOrder::Place.from_mobile("2125550199")
    assert_equal({ country: "CA", region: "BC", area_code: "604" }, PhoneNumberOrder::Place.from_mobile("6045550199").to_h)
  end

  test "the mobile's own area code is searched first, so the agent's number shares it" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "647" ]] = [ number("6475550188", sms: "0"), number("6475550189") ]
    @voipms.searches[[ "CA", "416" ]] = [ number("4165550100") ]

    ordering_on { order(agent, PhoneNumberOrder::Place.from_mobile("6475550123")) }

    assert_includes @voipms.calls, [ :search_numbers, "CA", "647" ]
    assert_equal [ "6475550189" ], @voipms.ordered
    assert_equal "6475550189", agent.reload.phone_number
  end

  test "with nothing free in the mobile's area code, its province's others are next" do
    agent = unnumbered_agent
    @voipms.searches[[ "CA", "437" ]] = [ number("4375550100") ]

    ordering_on { order(agent, PhoneNumberOrder::Place.from_mobile("6475550123")) }

    assert_equal [ [ :search_numbers, "CA", "647" ], [ :search_numbers, "CA", "437" ] ], @voipms.calls.first(2)
    assert_equal [ "4375550100" ], @voipms.ordered
  end

  test "a US mobile's agent is ordered a number in Canada by the person's time zone, at once, and that is logged" do
    agent = unnumbered_agent
    @owner.take_time_zone("America/Chicago")
    log = capture_log do
      assert_enqueued_with(job: PhoneNumberOrderJob, args: [ agent, { country: "CA", region: "MB" } ]) { PhoneNumberOrder.near_mobile(agent, "2125550123") }
    end
    assert_match "Agent #{agent.id}: a mobile outside Canada; its number is ordered in Canada by the person's time zone", log
  end

  test "a cap of 0 or no routing for the number leaves ordering off" do
    ordering_on(cap: 0) { assert_not PhoneNumberOrder.on? }
    ordering_on(routing: nil) { assert_not PhoneNumberOrder.on? }
    ordering_on { assert PhoneNumberOrder.on? }
  end

  test "the place is read from the proxy's visitor-location headers, for Canada only: elsewhere, the time zone places them" do
    place = PhoneNumberOrder::Place.from_headers("CF-IPCountry" => "ca", "CF-Region-Code" => "ON", "CF-IPCity" => "Toronto")
    assert_equal toronto, place
    assert_nil PhoneNumberOrder::Place.from_headers("CF-IPCountry" => "GB", "CF-Region-Code" => "ENG", "CF-IPCity" => "London")
    assert_nil PhoneNumberOrder::Place.from_headers({})
    assert_nil PhoneNumberOrder::Place.from_headers("CF-IPCountry" => "US", "CF-Region-Code" => "CA", "CF-IPCity" => "San Francisco")
  end

  test "a spare is bought for no agent, anywhere in Canada, no region, and kept unassigned with its texts calling back here" do
    everywhere(number("4165550100"))

    here { ordering_on { refill } }

    assert_equal [ "4165550100" ], @voipms.ordered
    assert_equal [ :search_numbers, "CA", "647" ], @voipms.calls.find { it.first == :search_numbers }
    assert_not @voipms.calls.any? { it.first.in?([ :numbers_in, :rate_centers_in ]) }, "no region is looked for"
    assert_equal [ [ nil, "4165550100", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
    assert_equal ours, @voipms.sms_callbacks["4165550100"]
  end

  test "with a spare held, none more is bought; with none, the cap still holds" do
    PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    everywhere(number("4165550101"))

    here { ordering_on { refill } }
    assert_empty @voipms.ordered

    assert unnumbered_agent.take_spare_number
    log = capture_log { here { ordering_on(cap: 1) { refill } } }
    assert_empty @voipms.ordered
    assert_match(/cap of 1/, log)
  end

  # phone_pool:release: a number taken out of the pool for good, such as a call box's
  # line, is kept as a row and never handed out. Still billed, it still counts toward the cap: a
  # refill never buys past it.
  test "a released number is never given out, and its row is kept" do
    released = PhoneNumberOrder.create!(number: "4165550100", state: "released")

    assert_nil PhoneNumberOrder.take_spare(unnumbered_agent)
    assert_equal "released", released.reload.state, "kept, not deleted"
    assert_nil released.agent_id
  end

  test "a released number still counts toward the cap, as it is still billed: at the cap the refill buys none, though no spare is left" do
    PhoneNumberOrder.create!(number: "4165550100", state: "released")
    @voipms.held << "4165550100"
    everywhere(number("4165550101"))

    assert_equal 1, PhoneNumberOrder.held(@voipms)
    log = capture_log { here { ordering_on(cap: 1) { refill } } }

    assert_empty @voipms.ordered
    assert_match(/cap of 1/, log)
    assert_equal [ [ "4165550100", "released" ] ], PhoneNumberOrder.order(:id).map { [ it.number, it.state ] }
  end

  test "the refill adopts no number it didn't order, even one on the account whose texts call back here: it buys a spare" do
    @voipms.held << "4165550100"
    @voipms.sms_callbacks["4165550100"] = ours
    everywhere(number("4165550101"))

    here { ordering_on { refill } }

    assert_equal [ [ nil, "4165550101", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
  end

  test "the refill is queued only once the spare is taken, so it buys the next" do
    spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    agent = unnumbered_agent
    taken_when_queued = []
    queued = ->(*, payload) { taken_when_queued << spare.reload.agent_id if payload[:job].is_a?(PhoneNumberOrderJob) }

    here { ordering_on { ActiveSupport::Notifications.subscribed(queued, "enqueue.active_job") { assert agent.take_spare_number } } }

    assert_equal [ agent.id ], taken_when_queued
  end

  test "a spare whose buy times out but was bought is adopted on the retry: bought once, texts on" do
    everywhere(number("4165550100"))
    @voipms.time_out_order = true

    here do
      ordering_on do
        assert_raises(PhoneNumberOrder::NotSettled) { refill }
        refill
      end
    end

    assert_equal [ "4165550100" ], @voipms.ordered
    assert_equal [ [ nil, "4165550100", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
    assert_includes @voipms.calls, [ :enable_sms, "4165550100" ]
  end

  test "through the real client, the refill job retries a timed-out buy and adopts the number rather than buying again" do
    install_voipms_settings
    bought, orders = [], 0
    stub_request(:post, /voip\.ms/).to_return do |request|
      form = voipms_form(request)
      case form["method"]
      when "searchDIDsCAN" then { body: { status: "success", dids: [ { did: "4165550100", sms: "1" } ] }.to_json }
      when "getDIDsInfo" then { body: { status: "success", dids: bought.map { { did: it, sms_url_callback: "" } } }.to_json }
      when "orderDID" then (orders += 1) && bought << form["did"] && raise(Net::ReadTimeout)
      else { body: { status: "success" }.to_json }
      end
    end

    here do
      ordering_on do
        assert_enqueued_with(job: PhoneNumberOrderJob, args: [ nil, nil ]) { PhoneNumberOrderJob.perform_now(nil, nil) }
        PhoneNumberOrderJob.perform_now(nil, nil)
      end
    end

    assert_equal 1, orders
    assert_equal [ [ nil, "4165550100", "spare" ] ], PhoneNumberOrder.pluck(:agent_id, :number, :state)
  ensure
    remove_voipms_settings
  end

  test "two sign-ups never take the same spare" do
    spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    first, second = unnumbered_agent("Scout"), unnumbered_agent("Pip")

    # The first takes it between the second's look and its take.
    raced = false
    race = ->(*, payload) do
      next if raced || !payload[:sql].start_with?("SELECT") || !payload[:sql].include?('"phone_number_orders"')
      raced = true
      assert first.take_spare_number
    end
    ActiveSupport::Notifications.subscribed(race, "sql.active_record") { assert_not second.take_spare_number }

    assert raced
    assert_equal "4165550100", first.reload.phone_number
    assert_nil second.reload.phone_number
    assert_equal first.id, spare.reload.agent_id
  end

  # A number never ordered here, typed into an agent's settings: its row, made as she goes, holds only who texted it STOP.
  test "numbers kept only for their STOPs are no part of the cap: one place left and fourteen of them, a sign-up still gets its number" do
    PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    kept = (10..23).map { "41655502#{it}" }.each { kept_for_stops it }
    @voipms.held.push("4165550100", *kept)
    everywhere(number("4165550101"))

    assert_equal 1, PhoneNumberOrder.held(@voipms), "what it was before their rows were made"
    agent = unnumbered_agent
    here { ordering_on(cap: 2) { order(agent, ontario) } }

    assert_equal [ "4165550101" ], @voipms.ordered
    assert_equal "4165550101", agent.reload.phone_number
    assert_equal 2, PhoneNumberOrder.held(@voipms), "the one ordered counts"
  end

  test "a number kept only for its STOPs is never ordered again, though voip.ms lists it as free" do
    kept_for_stops "4165550100"
    everywhere(number("4165550100"))

    here { ordering_on { order(unnumbered_agent, ontario) } }

    assert_empty @voipms.ordered
  end

  test "a number kept only for its STOPs is no spare for a sign-up, and is asked of voip.ms by nothing" do
    kept = kept_for_stops("4165550100")

    assert_nil PhoneNumberOrder.take_spare(unnumbered_agent)
    assert_equal [ "released", nil ], [ kept.reload.state, kept.agent_id ]
    assert_empty @voipms.calls
  end

  test "an agent whose own order is under way takes no spare: it keeps one number" do
    spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
    agent = unnumbered_agent
    PhoneNumberOrder.create!(agent:, number: "6475550100", state: "unknown")

    here { ordering_on { assert_not agent.take_spare_number } }

    assert_nil spare.reload.agent_id
    assert_nil agent.reload.phone_number
  end

  private
    def ordering_on(cap: 5, routing: "account:100001_agents", &block)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, cap) do
          with_setting(:voipms, :order_routing, routing) do
            with_setting(:voipms, :order_pop, "16", &block)
          end
        end
      end
    end

    def kept_for_stops(number)
      unnumbered_agent("Wren").tap { it.update_columns(phone_number: number, texts_stopped: [ "6045550199" ]) }.destroy!
      PhoneNumberOrder.all.find { it.number == number } || flunk("no row keeps #{number}'s STOPs")
    end

    def refill = PhoneNumberOrder.refill(@voipms, random: Random.new(1))

    # This install, at its address, with a token its texts call back with.
    def here(&block)
      with_setting(:app, :url, "https://x.test") { with_setting(:voipms, :sms_token, "t" * 32, &block) }
    end

    def ours = "https://x.test/sms/#{"t" * 32}?id={ID}&from={FROM}&to={TO}&message={MESSAGE}"

    def order(agent, place, random: Random.new(1))
      PhoneNumberOrder.for(agent, place, voipms: @voipms, random:)
    end

    def toronto = PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: "Toronto")
    def ontario = PhoneNumberOrder::Place.new(country: "CA", region: "ON", city: nil)

    def unnumbered_agent(name = "Scout") = @owner.start_agent(name)

    # `listed` in every area code searched.
    def everywhere(listed) = PhoneNumberOrder::Place::SEARCHED.values.flatten.each { @voipms.searches[[ "CA", it ]] = [ listed ] }

    def number(did, sms: "1") = { "did" => did, "sms" => sms }

    def capture_log
      output = StringIO.new
      previous = Rails.logger
      Rails.logger = ActiveSupport::BroadcastLogger.new(previous, ActiveSupport::Logger.new(output))
      yield
      output.string
    ensure
      Rails.logger = previous
    end

    def with_push_for_owner
      install_push_settings
      subscribe(@owner)
      yield
    ensure
      remove_push_settings
    end

    def assert_owner_push_notice(agent)
      deliveries = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
      assert_equal [ @owner ], deliveries.map { ActiveJob::Arguments.deserialize(it["arguments"]).first }
      assert_equal "#{agent.name} has no phone number yet", deliveries.sole["arguments"].last["title"]
    end
end
