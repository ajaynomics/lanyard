# The time zone a browser reports (Intl: "America/Toronto") as the name an
# agent's zone is kept by ("Eastern Time (US & Canada)"), which its settings
# choose from: that place's own name where there is one, else the first zone
# whose clocks read the same in winter and in summer. Nil for no zone.
class BrowserTimeZone
  def self.rails_name(identifier) = new(identifier).rails_name

  def initialize(identifier)
    @identifier = identifier.to_s.strip
  end

  def rails_name
    return unless (zone = tzinfo)
    named(zone) || same_clocks(zone)
  end

  private
    def tzinfo
      TZInfo::Timezone.get(@identifier) if @identifier.present?
    rescue TZInfo::InvalidTimezoneIdentifier
      nil
    end

    # Several names may share one zone (Edinburgh, London): the place's own first.
    def named(zone)
      city = @identifier.split("/").last.tr("_", " ")
      ActiveSupport::TimeZone.all.select { same_zone?(it, zone) }.min_by { it.name == city ? 0 : 1 }&.name
    end

    # By name too: a machine reading the system's zone files, not tzinfo-data, has
    # UTC as itself where the zones have it as Etc/UTC.
    def same_zone?(named, zone)
      named.name == @identifier || named.tzinfo.canonical_identifier == zone.canonical_identifier
    end

    def same_clocks(zone)
      ActiveSupport::TimeZone.all.find { offsets(it.tzinfo) == offsets(zone) }&.name
    end

    # Mid-January and mid-July: winter and summer on either side of the equator.
    def offsets(zone)
      year = Time.current.year
      [ Time.utc(year, 1, 15), Time.utc(year, 7, 15) ].map { zone.observed_utc_offset(it) }
    end
end
