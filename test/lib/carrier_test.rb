require "test_helper"

class CarrierTest < ActiveSupport::TestCase
  Carrier = DurableAssistants::Carrier

  test "configured? is false when neither voip.ms nor Telnyx is configured" do
    with_setting(:voipms, :username, nil) do
      with_setting(:voipms, :password, nil) do
        with_setting(:telnyx, :api_key, nil) do
          with_setting(:telnyx, :pool, nil) do
            assert_equal false, Carrier.configured?
          end
        end
      end
    end
  end

  test "configured? is true when voip.ms is configured" do
    with_setting(:voipms, :username, "texts@example.com") do
      with_setting(:voipms, :password, "synthetic-api-password") do
        assert_equal true, Carrier.configured?
      end
    end
  end

  test "configured? is true when Telnyx is configured and has a number in its pool" do
    with_setting(:telnyx, :api_key, "SyntheticTelnyxKeyForTests") do
      with_setting(:telnyx, :pool, [ "+16475550123" ]) do
        assert_equal true, Carrier.configured?
      end
    end
  end

  test "configured? is false when Telnyx has an api key but an empty pool" do
    with_setting(:telnyx, :api_key, "SyntheticTelnyxKeyForTests") do
      with_setting(:telnyx, :pool, []) do
        assert_equal false, Carrier.configured?
      end
    end
  end

  test "configured? is false when Telnyx has a pool but no api key" do
    with_setting(:voipms, :username, nil) do
      with_setting(:voipms, :password, nil) do
        with_setting(:telnyx, :api_key, nil) do
          with_setting(:telnyx, :pool, [ "+16475550123" ]) do
            assert_equal false, Carrier.configured?
          end
        end
      end
    end
  end
end
