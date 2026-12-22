require "test_helper"
require "pp"

# A setting printed (inspect, to_s, pp: what `bin/rails runner 'p ...'` shows)
# names a secret but never shows its value (DurableAssistants::HidesSecrets);
# reading it is unchanged.
class SecretsPrintingTest < ActiveSupport::TestCase
  SECRETS = %w[ crm-key-0123 client-secret-4567 token-89ab password-cdef ].freeze

  test "printing a connector's settings never shows a secret, at any depth, and shows the rest" do
    Dir.mktmpdir("connectors") do |directory|
      local = Pathname(directory).join("install_connectors.local.yml")
      local.write(<<~YAML)
        test:
          scratch_crm:
            url: https://crm.example.com
            api_key: crm-key-0123
            oauth:
              client_secret: client-secret-4567
            servers:
              - token: token-89ab
            password: password-cdef
      YAML
      connectors = DurableAssistants.install_connectors(Rails.application.config_for(:install_connectors), local)
      crm = connectors[:scratch_crm]

      [ connectors, crm, crm[:oauth], crm[:servers].first ].each do |settings|
        [ settings.inspect, settings.to_s, PP.pp(settings, +"") ].each do |printed|
          SECRETS.each { |secret| assert_not_includes printed, secret }
        end
      end
      assert_includes crm.inspect, "https://crm.example.com"
      assert_includes crm.inspect, "[FILTERED]"
      assert_equal "crm-key-0123", connectors.dig(:scratch_crm, :api_key)
    end
  end

  test "every service's settings print without their secrets, and still read them" do
    with_setting(:voice, :api_key, "voice-key-0123") do # gitleaks:allow
      assert_not_includes DurableAssistants.config(:voice).inspect, "voice-key-0123"
      assert_not_includes Rails.application.config.x.voice.to_s, "voice-key-0123"
      assert_equal "voice-key-0123", DurableAssistants.config(:voice, :api_key)
    end
  end
end
