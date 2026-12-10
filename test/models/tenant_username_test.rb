require "test_helper"

class TenantUsernameTest < ActiveSupport::TestCase
  def private_lists
    { reserved_names: %w[ workshop care-desk ], folded_reservations: %w[ limbro ],
      ldnoobw: [ "vezlop", "zorlek", "fenmir", "ponter", "kelm nor" ], substring_exceptions: %w[ vezlop zorlek fenmir ] }
  end

  test "valid short names and actual routes are held even without a dictionary" do
    assert_equal :held, TenantUsername.new("a").status
    assert_equal :held, TenantUsername.new("Ab1D").status
    assert_equal :held, TenantUsername.new("a-b").status
    assert_equal :held, TenantUsername.new("Workspaces").status
    assert_equal :held, TenantUsername.new("WorK-spaces0").status
    assert_equal "fable", TenantUsername.new("Fable").name
    assert_equal :review_required, TenantUsername.new("Fable").status
    assert_equal :eligible, TenantUsername.new("Fable", dictionary: TenantUsername::Dictionary.new(**private_lists)).status
  end

  test "normalizes ASCII and refuses invalid, empty or long names" do
    [ nil, "", 12, "-fable", "fable-", "fa--ble", " fable", "fable ", "fa_ble", "éclair", "Kable", "a" * 31 ].each do |value|
      assert_equal :invalid, TenantUsername.new(value).status
    end
    assert_equal :review_required, TenantUsername.new("ab-c9").status
    assert_equal :review_required, TenantUsername.new("a" * 30).status
  end

  test "holds explicitly reserved names in their normalized, compact and permitted folded forms" do
    dictionary = TenantUsername::Dictionary.new(**private_lists)
    %w[ WORKSHOP wo-rk-shop5 Care-Desk caredesk l1mbr0 11mbr0 ].each do |name|
      assert_equal :held, TenantUsername.new(name, dictionary:).status
    end
    %w[ outsideworkshop outsidecare-desk limbroish ].each do |name|
      assert_equal :eligible, TenantUsername.new(name, dictionary:).status
    end
  end

  test "whole words and phrases are folded; only exact reviewed exceptions can match inside a longer name" do
    dictionary = TenantUsername::Dictionary.new(**private_lists)
    %w[ ponter night-p0nt3r ponter92 acvezlopxx acv3zl0pxx ac-vez-lopxx kelm-nor day-k3lm-n0r-fern pon-ter ].each do |name|
      assert_equal :held, TenantUsername.new(name, dictionary:).status
    end
    %w[ xponterxx ponterish-night p0nt3rret x-pon-ter-leaf kelmnorth castle ].each do |name|
      assert_equal :eligible, TenantUsername.new(name, dictionary:).status
    end
    invalid_subsets = [ %w[ limbro zorlek fenmir ], %w[ vezlo zorlek fenmir ], %w[ Vezlop zorlek fenmir ], %w[ vezlop ] ]
    invalid_subsets.each do |exceptions|
      assert_raises(ArgumentError) do
        TenantUsername::Dictionary.new(**private_lists.merge(substring_exceptions: exceptions))
      end
    end
  end

  test "accepts only the pinned and complete file owned by this process without leaking contents" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "words.json")
      data = private_lists.to_json
      digest = Digest::SHA256.hexdigest(data)
      File.write(path, data, perm: 0o600)

      dictionary = TenantUsername::Dictionary.from_private_file(path, sha256: digest)
      assert_equal :held, TenantUsername.new("outer-v3zl0p-inner", dictionary:).status
      assert_equal :eligible, TenantUsername.new("fernwood", dictionary:).status

      File.chmod(0o644, path)
      assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(path, sha256: digest) }
      File.chmod(0o600, path)
      assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(path, sha256: "0" * 64) }
      link = File.join(directory, "symlink.json")
      File.symlink(path, link)
      assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(link, sha256: digest) }
      assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(File.join(directory, "absent.json"), sha256: digest) }

      File.write(path, '{"hidden-source-marker":')
      invalid = Digest::SHA256.file(path).hexdigest
      error = assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(path, sha256: invalid) }
      assert_not_includes error.message, "hidden-source-marker"
      assert_nil error.cause

      File.write(path, private_lists.merge(ldnoobw: []).to_json)
      empty = Digest::SHA256.file(path).hexdigest
      assert_raises(TenantUsername::Dictionary::Invalid) { TenantUsername::Dictionary.from_private_file(path, sha256: empty) }
    end
  end

  test "says why a name may not be claimed, after its @name, or nothing" do
    dictionary = TenantUsername::Dictionary.new(**private_lists)
    assert_equal "is too short. Use 5 characters or more.", TenantUsername.new("abcd").refusal
    assert_equal "isn't available. Try another.", TenantUsername.new("work-spaces").refusal
    assert_equal "isn't available. Try another.", TenantUsername.new("night-p0nt3r", dictionary:).refusal
    assert_match(/single hyphens/, TenantUsername.new("fa--ble").refusal)
    assert_nil TenantUsername.new("fable").refusal
    assert_nil TenantUsername.new("fable", dictionary:).refusal
  end

  test "the install's word list is read once from its private file, and none is used without one" do
    assert_nil TenantUsername.dictionary
    Dir.mktmpdir do |directory|
      path = File.join(directory, "words.json")
      File.write(path, private_lists.to_json, perm: 0o600)
      with_setting(:usernames, :dictionary_path, path) do
        with_setting(:usernames, :dictionary_sha256, Digest::SHA256.file(path).hexdigest) do
          assert_same TenantUsername.dictionary, TenantUsername.dictionary
          assert TenantUsername.dictionary.held?("ponter")
        end
      end
    end
  end
end
