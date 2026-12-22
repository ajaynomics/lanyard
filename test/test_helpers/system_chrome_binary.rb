# Locates the Chrome/Chromium executable for custom Selenium system-test drivers
# and fails loudly when CHROME_BIN or the standard system paths are missing or
# not executable, rather than silently leaving options.binary unset.
module SystemChromeBinary
  CANDIDATES = %w[
    /opt/chrome-for-testing/chrome-linux64/chrome
    /usr/bin/chromium
    /usr/bin/chromium-browser
    /usr/bin/google-chrome
    /usr/bin/google-chrome-stable
  ].freeze
  PATH_NAMES = %w[chromium chromium-browser google-chrome google-chrome-stable chrome].freeze

  def self.find!(env: ENV, candidates: CANDIDATES, path_names: PATH_NAMES)
    configured = env["CHROME_BIN"].to_s
    unless configured.empty?
      return configured if File.executable?(configured)
      raise "CHROME_BIN=#{configured.inspect} is missing or not executable"
    end

    from_candidates = candidates.find { |path| File.executable?(path) }
    return from_candidates if from_candidates

    from_path = env["PATH"].to_s.split(File::PATH_SEPARATOR).each do |dir|
      next if dir.empty?
      found = path_names.map { |name| File.join(dir, name) }.find { |path| File.executable?(path) }
      break found if found
    end
    return from_path if from_path.is_a?(String)

    raise("No executable Chrome/Chromium binary found (checked #{candidates.join(", ")} and PATH); set CHROME_BIN")
  end
end
