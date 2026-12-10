# Where a person is, for a texting number near them. Every number is
# Canadian: voip.ms lists no US numbers to the install's account. So a place
# is a province: the person's own where it is known (a Canadian mobile, or
# the proxy's headers), else the one their time zone is given (from_time_zone);
# with a city and an area code where known.
class PhoneNumberOrder::Place < Data.define(:country, :region, :city, :area_code)
  # Canada's area codes, by the province voip.ms lists them in. One shared by
  # provinces or territories is listed under the one ZONE_OF names.
  AREA_CODES = {
    "ON" => %w[ 226 249 289 343 365 382 416 437 519 548 613 647 683 705 742 753 807 905 942 ],
    "QC" => %w[ 263 354 367 418 438 450 468 514 579 581 819 873 ],
    "BC" => %w[ 236 250 257 604 672 778 ], "AB" => %w[ 368 403 587 780 825 ], "MB" => %w[ 204 431 584 ],
    "SK" => %w[ 306 474 639 ], "NS" => %w[ 782 902 ], "NB" => %w[ 428 506 ], "NL" => %w[ 709 879 ], "YT" => %w[ 867 ]
  }.freeze

  # The area codes a province's numbers are searched in, first to last: its
  # biggest city's. voip.ms answers a search by area code quickly, where a
  # whole province's list can time out.
  SEARCHED = {
    "BC" => %w[ 604 778 236 ], "AB" => %w[ 403 587 780 825 ], "MB" => %w[ 204 431 ], "SK" => %w[ 306 639 ],
    "ON" => %w[ 647 437 416 ], "QC" => %w[ 514 438 ], "NS" => %w[ 902 782 ], "NB" => %w[ 506 ], "NL" => %w[ 709 ], "YT" => %w[ 867 ]
  }.freeze

  # Canada's time zones, west to east, each by the province it is given:
  # Vancouver, Calgary and Edmonton, Winnipeg, Toronto, Halifax, St. John's.
  ZONES = %w[ BC AB MB ON NS NL ].freeze

  # A province in another's zone.
  ZONE_OF = { "YT" => "AB", "SK" => "MB", "QC" => "ON", "NB" => "NS" }.freeze

  # A Canadian zone names its province.
  PROVINCE_ZONES = {
    "America/Vancouver" => "BC", "America/Whitehorse" => "YT", "America/Edmonton" => "AB", "America/Regina" => "SK",
    "America/Winnipeg" => "MB", "America/Toronto" => "ON", "America/Montreal" => "QC", "America/Halifax" => "NS",
    "America/Moncton" => "NB", "America/St_Johns" => "NL"
  }.freeze

  # Any other, by its standard offset from UTC: Hawaii and Alaska are given
  # Pacific's province, the US's zones their Canadian ones.
  OFFSETS = {
    -10.hours => "BC", -9.hours => "BC", -8.hours => "BC", -7.hours => "AB", -6.hours => "MB",
    -5.hours => "ON", -4.hours => "NS", -3.5.hours => "NL"
  }.transform_keys(&:to_i).freeze

  def initialize(country: "CA", region: nil, city: nil, area_code: nil) = super

  # The proxy's visitor-location headers. A hint, not trusted: a request that
  # reached the app without the proxy could send its own. At worst that moves
  # which area the number is in, not what it costs. Canada's only; anywhere
  # else, the person's time zone places them.
  HEADERS = { country: "CF-IPCountry", region: "CF-Region-Code", city: "CF-IPCity" }.freeze

  def self.from_headers(headers)
    return unless headers[HEADERS[:country]].to_s.casecmp?("CA")

    new(region: headers[HEADERS[:region]].presence&.upcase, city: headers[HEADERS[:city]].presence)
  end

  # The person's time zone: the one they saved, else the one their browser
  # gave signing up.
  def self.of(user) = from_time_zone(user&.browser_time_zone)

  def self.from_time_zone(name)
    zone = ActiveSupport::TimeZone[name.to_s]&.tzinfo or return
    region = PROVINCE_ZONES[zone.name] || OFFSETS[zone.current_period.base_utc_offset]
    new(region:) if region
  end

  # A Canadian mobile's area code, for a number in it; nil for any other.
  def self.from_mobile(number)
    area_code = number.to_s[0, 3]
    region = AREA_CODES.find { |_, codes| codes.include?(area_code) }&.first
    new(region:, area_code:) if region
  end

  # A Canadian postal code's first letter names its province (Canada Post), without a geocoder. Prince Edward
  # Island's numbers are listed with Nova Scotia's, and the territories' with Yukon's (AREA_CODES).
  POSTAL_REGIONS = {
    "A" => "NL", "B" => "NS", "C" => "NS", "E" => "NB", "G" => "QC", "H" => "QC", "J" => "QC", "K" => "ON", "L" => "ON",
    "M" => "ON", "N" => "ON", "P" => "ON", "R" => "MB", "S" => "SK", "T" => "AB", "V" => "BC", "X" => "YT", "Y" => "YT"
  }.freeze
  POSTAL_CODE = /\b([ABCEGHJ-NPRSTVXY]\d[ABCEGHJ-NPRSTV-Z]) ?\d[ABCEGHJ-NPRSTV-Z]\d\b/i

  # A province written out in capitals, for an address without a postal code.
  PROVINCES = AREA_CODES.keys.index_with(&:itself).merge("PE" => "NS", "NT" => "YT", "NU" => "YT").freeze
  PROVINCE = /\b(#{PROVINCES.keys.join("|")})\b/

  # A province written out, in any case or accent, PEI, or abbreviated in lower case: each its abbreviation.
  PROVINCE_NAMES = {
    "ontario" => "ON", "quebec" => "QC", "british columbia" => "BC", "nova scotia" => "NS", "newfoundland and labrador" => "NL",
    "prince edward island" => "PE", "pei" => "PE", "new brunswick" => "NB", "manitoba" => "MB", "saskatchewan" => "SK",
    "alberta" => "AB", "yukon" => "YT", "northwest territories" => "NT", "nunavut" => "NU"
  }.merge(PROVINCES.keys.index_by(&:downcase)).freeze
  WRITTEN_PROVINCE = /\b(#{PROVINCE_NAMES.keys.sort_by { -it.length }.join("|")})\b/
  # A US state and ZIP code: an address in the US, whose "Ontario, CA" is no province.
  US_ZIP = /\b[A-Z]{2},? \d{5}(?:-\d{4})?\b/

  # The territories off Yukon's zone: the Northwest Territories (X, NT) keep Mountain time, Baffin Island (X0A, and
  # Nunavut named alone, Iqaluit's) Eastern.
  TERRITORY_ZONES = { "X0A" => "America/Iqaluit", "X" => "America/Edmonton", "NT" => "America/Edmonton", "NU" => "America/Iqaluit" }.freeze

  # A zone in words: its region's where it keeps the region's clock all year, daylight saving included (Saskatchewan's
  # all year without it); else its city's (Mountain would be wrong half the year for Yukon, Creston or Phoenix).
  ZONE_WORDS = {
    "Pacific time" => %w[ America/Vancouver America/Los_Angeles ],
    "Mountain time" => %w[ America/Edmonton America/Yellowknife America/Inuvik America/Cambridge_Bay America/Denver America/Boise ],
    "Saskatchewan time" => %w[ America/Regina America/Swift_Current ],
    "Central time" => %w[ America/Winnipeg America/Rankin_Inlet America/Resolute America/Rainy_River America/Chicago ],
    "Eastern time" => %w[ America/Toronto America/Montreal America/Iqaluit America/Pangnirtung America/Nipigon America/Thunder_Bay
      America/New_York America/Detroit ],
    "Atlantic time" => %w[ America/Halifax America/Glace_Bay America/Moncton America/Goose_Bay ],
    "Newfoundland time" => %w[ America/St_Johns ]
  }.flat_map { |words, zones| zones.map { [ it, words ] } }.to_h.freeze

  def self.zone_words(zone) = ZONE_WORDS[zone] || "#{zone.split("/").last.tr("_", " ")} time"

  # A street address's province, by its postal code, else a province in capitals; nil for neither.
  def self.from_address(address)
    key = address_key(address) or return
    new(region: key.length == 3 ? POSTAL_REGIONS[key.first] : PROVINCES[key])
  end

  # The zone a street address is in, for her hours where the person is: before the browser's and the cell's.
  def self.address_time_zone(address)
    key = address_key(address) or return
    TERRITORY_ZONES.values_at(key, key.first).compact.first || PROVINCE_ZONES.key(from_address(address).region)
  end

  # The last postal code's first three characters, else the last province written after the street, else the last
  # in capitals anywhere.
  def self.address_key(address)
    text = address.to_s
    text.scan(POSTAL_CODE).last&.first&.upcase || written_province(text) || text.scan(PROVINCE).last&.first
  end

  # Read after the first comma, so a street named for one ("12 Ontario St, Halifax") never places her; none in a US address.
  def self.written_province(text)
    _, comma, after = text.partition(",")
    return if comma.empty? || text.match?(US_ZIP)
    PROVINCE_NAMES[ActiveSupport::Inflector.transliterate(after).downcase.scan(WRITTEN_PROVINCE).last&.first]
  end
  private_class_method :address_key, :written_province

  # The busiest US area codes off Pacific time, by zone. Any other is left Pacific, the starter's.
  US_AREA_CODES = {
    "America/New_York" => %w[ 202 212 215 305 332 347 404 617 646 718 917 929 ],
    "America/Chicago" => %w[ 214 281 312 469 512 713 773 832 872 972 ],
    "America/Denver" => %w[ 303 720 801 ], "America/Phoenix" => %w[ 480 602 ]
  }.freeze

  # A mobile's zone, for a person whose browser gave none: a Canadian one by its province's, a US one by
  # US_AREA_CODES. Nil for any other.
  def self.time_zone(number)
    place = from_mobile(number)
    place ? PROVINCE_ZONES.key(place.region) : US_AREA_CODES.find { |_, codes| codes.include?(number.to_s[0, 3]) }&.first
  end

  # Kept as a job's argument, without what is unknown.
  def self.from_h(hash) = hash && new(**hash.to_h.symbolize_keys.slice(*members))
  def to_h = super.compact

  # Where its number is searched for, first to last: its own area code; its
  # province's; its zone's; the nearer zones', west first of two as near;
  # then the rest of Canada's. With no province, Toronto's zone first. At most
  # SEARCHES, so a slow voip.ms can't hold an order past its job's lock.
  SEARCHES = 6

  def area_codes
    [ area_code, *provinces.flat_map { SEARCHED.fetch(it, []) } ].compact.uniq.first(SEARCHES)
  end

  def canadian? = country == "CA"

  private
    def provinces
      home = ZONES.index(ZONE_OF.fetch(region, region)) || ZONES.index("ON")
      nearer = ZONES.each_with_index.sort_by { |_, at| [ (at - home).abs, at ] }.map(&:first)
      [ region, *nearer, *SEARCHED.keys ].compact.uniq
    end
end
