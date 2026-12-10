class TenantUsername
  SELF_SERVE_LENGTH = 5..30
  FORMAT = /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  TOP_LEVEL = %r{\A/([a-z0-9-]+)(?=/|\(|\z)}

  attr_reader :name

  # The install's private word list (USERNAMES__DICTIONARY_PATH, pinned by
  # USERNAMES__DICTIONARY_SHA256), or nil where it gives none. One it gives
  # that will not load is reported and not used: sign-up goes on.
  def self.dictionary
    path, sha256 = DurableAssistants.config(:usernames, :dictionary_path), DurableAssistants.config(:usernames, :dictionary_sha256)
    return if path.blank?

    (@dictionaries ||= {})[[ path, sha256 ]] ||= Dictionary.from_private_file(path, sha256: sha256.to_s)
  rescue Dictionary::Invalid => error
    Rails.error.report(error, handled: true)
    nil
  end

  def self.normalize(value)
    return unless value.is_a?(String) && value.ascii_only? && value.bytesize.between?(1, SELF_SERVE_LENGTH.end)

    normalized = value.downcase
    normalized if FORMAT.match?(normalized)
  end

  def initialize(value, routes: Rails.application.routes.routes, dictionary: nil)
    @name, @routes, @dictionary = self.class.normalize(value), routes, dictionary
  end

  # Eligibility is not availability. Only the database can grant a claim.
  def status
    return :invalid unless name
    return :held if name.length < SELF_SERVE_LENGTH.begin || reserved_route? || @dictionary&.held?(name)

    @dictionary ? :eligible : :review_required
  end

  # Why it may not be claimed, as the username form says it after "@name", or nil.
  def refusal
    case status
    when :invalid then "won't work. Use letters, numbers and single hyphens between them, up to 30 characters."
    when :held then name.length < SELF_SERVE_LENGTH.begin ? "is too short. Use #{SELF_SERVE_LENGTH.begin} characters or more." : "isn't available. Try another."
    end
  end

  private
    def reserved_route?
      stripped = name.delete("0-9-")
      @routes.any? do |route|
        route_name = route.path.spec.to_s[TOP_LEVEL, 1]
        route_name && route_name.delete("0-9-") == stripped
      end
    end
end
