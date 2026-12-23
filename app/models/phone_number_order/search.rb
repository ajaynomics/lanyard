# The number to order for a place (PhoneNumberOrder): one in Canada, picked
# at random, from the person's own rate centre when the city is known, else
# from the first of its area codes with one free (Place#area_codes). Never
# one voip.ms says takes no texts, or one an agent here already has. A list
# voip.ms refuses, or an area code with nothing free, counts as empty, so the
# search moves on; nothing is bought here.
class PhoneNumberOrder::Search
  attr_reader :last_error

  def initialize(voipms, place, random)
    @voipms, @place, @random = voipms, place || PhoneNumberOrder::Place.new, random
  end

  def number
    in_rate_center || by_area_code
  end

  private
    def in_rate_center
      return unless @place.region && @place.city

      rate_centers = listing("#{@place.region}, CA") { @voipms.rate_centers_in(country: "CA", region: @place.region) }
      rate_center = rate_centers.find { it.casecmp?(@place.city) }
      pick(listing("#{rate_center}, #{@place.region}") { @voipms.numbers_in(country: "CA", region: @place.region, rate_center:) }) if rate_center
    end

    def by_area_code
      @place.area_codes.lazy
        .filter_map { |code| pick(listing("area code #{code}") { @voipms.search_numbers(country: "CA", starting: code) }) }
        .first
    end

    def listing(where)
      yield
    rescue DurableAssistants::Voipms::Error => error
      @last_error = error
      Rails.logger.warn("No numbers listed for #{where}: #{error.message}; looking elsewhere")
      []
    end

    def pick(listed)
      numbers = listed.reject { it["sms"].to_s == "0" }.map { it["did"].to_s }.grep(Agent::PHONE_NUMBER).uniq
      taken = Agent.where(phone_number: numbers).pluck(:phone_number) # tenancy-ok: a number can belong to only one agent across the install
      released = PhoneNumberOrder.released.map(&:number) # tenancy-ok: the install's, one a carrier has back and lists again
      (numbers - taken - released).sample(random: @random)
    end
end
