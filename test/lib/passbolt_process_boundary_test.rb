require "test_helper"
require "fileutils"

# Verifies the real child-process boundary between DurableAssistants::Passbolt
# and `passbolt` / `passbolt-save`: every account on the host can read
# /proc/<pid>/cmdline, so a password must cross on stdin only and the child
# environment must stay restricted to the unsetenv_others allowlist.
class PassboltProcessBoundaryTest < ActiveSupport::TestCase
  FIXTURE = Rails.root.join("test/fixtures/files/passbolt-proc-recorder")
  PRIVATE_KEY = "-----BEGIN PGP PRIVATE KEY BLOCK-----\nsynthetic-boundary-key\n-----END PGP PRIVATE KEY BLOCK-----"
  PASSPHRASE = "synthetic-boundary-passphrase"
  CANARY_KEY = "PASSBOLT_BOUNDARY_CANARY"
  CANARY_VALUE = "must-not-cross-unsetenv-others"

  ALLOWLISTED_ENV_KEYS = %w[
    HOME
    INTERNAL_HOSTS
    PATH
    SERVERADDRESS
    USERPASSWORD
    USERPRIVATEKEY
    XDG_CONFIG_HOME
  ].freeze

  setup do
    # Under the app's own tmp, not /tmp, which a CI host may mount noexec.
    @bin_dir = Dir.mktmpdir("passbolt-proc", Rails.root.join("tmp"))
    %w[ passbolt passbolt-save ].each do |command|
      target = File.join(@bin_dir, command)
      FileUtils.cp(FIXTURE, target)
      File.chmod(0o755, target)
    end

    @previous_path = ENV["PATH"]
    @previous_canary = ENV[CANARY_KEY]
    ENV["PATH"] = "#{@bin_dir}:#{@previous_path}"
    ENV[CANARY_KEY] = CANARY_VALUE

    @previous_passbolt = Rails.application.config.x.passbolt.dup
    Rails.application.config.x.passbolt.merge!(
      url: "http://passwords.example",
      private_key: PRIVATE_KEY,
      passphrase: PASSPHRASE
    )
  end

  teardown do
    ENV["PATH"] = @previous_path if @previous_path
    if @previous_canary.nil?
      ENV.delete(CANARY_KEY)
    else
      ENV[CANARY_KEY] = @previous_canary
    end
    Rails.application.config.x.passbolt.replace(@previous_passbolt) if @previous_passbolt
    FileUtils.rm_rf(@bin_dir) if @bin_dir
  end

  test "save passes the password on stdin only and limits env to the unsetenv_others allowlist" do
    password = "pb-save-secret-#{SecureRandom.hex(8)}"
    answer = "pb-save-answer-#{SecureRandom.hex(8)}"

    saved = DurableAssistants::Passbolt.save(
      nil,
      name: "Library",
      address: "https://library.example",
      username: "maya",
      password:,
      account: "acct-42",
      answers: [ { question: "First pet?", answer: } ]
    )
    assert_equal({ "id" => "9a1" }, saved)

    records = read_records
    assert_equal %w[ passbolt passbolt-save ], records.map { it.fetch(:command) }

    list_record, save_record = records
    assert_boundary(list_record, forbidden_in_cmdline: [ password, answer, PASSPHRASE, PRIVATE_KEY ],
      forbidden_in_environ: [ password, answer, CANARY_VALUE ])
    assert_equal "", list_record.fetch(:stdin)

    assert_boundary(save_record, forbidden_in_cmdline: [ password, answer, PASSPHRASE, PRIVATE_KEY ],
      forbidden_in_environ: [ password, answer, CANARY_VALUE ])
    assert_empty command_args(save_record)

    payload = JSON.parse(save_record.fetch(:stdin))
    assert_equal password, payload["password"]
    assert_equal [ { "question" => "First pet?", "answer" => answer } ], payload["answers"]
    assert_equal "Library", payload["name"]
  end

  test "fill passes the password on stdin only and limits env to the unsetenv_others allowlist" do
    password = "pb-fill-secret-#{SecureRandom.hex(8)}"
    answer = "pb-fill-answer-#{SecureRandom.hex(8)}"

    filled = DurableAssistants::Passbolt.fill(
      nil,
      "7f0c",
      username: "maya",
      password:,
      account: "acct-42",
      answers: [ { question: "First pet?", answer: } ]
    )
    assert_equal({ "id" => "7f0c" }, filled)

    records = read_records
    assert_equal %w[ passbolt-save ], records.map { it.fetch(:command) }

    fill_record = records.first
    assert_boundary(fill_record, forbidden_in_cmdline: [ password, answer, PASSPHRASE, PRIVATE_KEY ],
      forbidden_in_environ: [ password, answer, CANARY_VALUE ])
    assert_equal [ "fill" ], command_args(fill_record)

    payload = JSON.parse(fill_record.fetch(:stdin))
    assert_equal "7f0c", payload["id"]
    assert_equal password, payload["password"]
    assert_equal [ { "question" => "First pet?", "answer" => answer } ], payload["answers"]
  end

  test "update passes the password on stdin only and limits env to the unsetenv_others allowlist" do
    password = "pb-update-secret-#{SecureRandom.hex(8)}"
    answer = "pb-update-answer-#{SecureRandom.hex(8)}"

    updated = DurableAssistants::Passbolt.update(
      nil,
      "7f0c",
      username: "maya",
      password:,
      account: "acct-42",
      answers: [ { question: "First pet?", answer: } ]
    )
    assert_equal({ "id" => "7f0c" }, updated)

    records = read_records
    assert_equal %w[ passbolt-save ], records.map { it.fetch(:command) }

    update_record = records.first
    assert_boundary(update_record, forbidden_in_cmdline: [ password, answer, PASSPHRASE, PRIVATE_KEY ],
      forbidden_in_environ: [ password, answer, CANARY_VALUE ])
    assert_equal [ "update" ], command_args(update_record)

    payload = JSON.parse(update_record.fetch(:stdin))
    assert_equal "7f0c", payload["id"]
    assert_equal password, payload["password"]
    assert_equal [ { "question" => "First pet?", "answer" => answer } ], payload["answers"]
  end

  test "sign_in keeps secrets off cmdline and limits env to the unsetenv_others allowlist" do
    entry = DurableAssistants::Passbolt.sign_in(nil, "7f0c")
    assert_equal "stored-entry-password", entry.password

    records = read_records
    assert_equal %w[ passbolt ], records.map { it.fetch(:command) }

    read_record = records.first
    assert_boundary(read_record, forbidden_in_cmdline: [ PASSPHRASE, PRIVATE_KEY, "stored-entry-password" ],
      forbidden_in_environ: [ "stored-entry-password", CANARY_VALUE ])
    assert_equal "", read_record.fetch(:stdin)
    assert_equal %w[ get resource --id 7f0c ], command_args(read_record).first(4)
  end

  test "sign_ins keeps secrets off cmdline and limits env to the unsetenv_others allowlist" do
    entries = DurableAssistants::Passbolt.sign_ins(nil)
    assert_equal [ "Bank" ], entries.map(&:name)
    assert_nil entries.first.password

    records = read_records
    assert_equal %w[ passbolt ], records.map { it.fetch(:command) }

    list_record = records.first
    assert_boundary(list_record, forbidden_in_cmdline: [ PASSPHRASE, PRIVATE_KEY ],
      forbidden_in_environ: [ CANARY_VALUE ])
    assert_equal "", list_record.fetch(:stdin)
    assert_equal %w[ list resource ], command_args(list_record).first(2)
  end

  private
    def read_records
      dirs = Dir.glob(File.join(@bin_dir, "call-*")).sort_by { |path| path[/call-(\d+)\z/, 1].to_i }
      assert_not_empty dirs, "stand-in passbolt executable never ran"
      dirs.map do |dir|
        {
          command: File.read(File.join(dir, "command")),
          cmdline: File.binread(File.join(dir, "cmdline")).split("\0"),
          environ: File.binread(File.join(dir, "environ")).split("\0"),
          stdin: File.binread(File.join(dir, "stdin"))
        }
      end
    end

    def command_args(record)
      cmdline = record.fetch(:cmdline)
      script_index = cmdline.index { |arg| arg.start_with?("#{@bin_dir}/") }
      assert script_index, "stand-in script path missing from /proc/self/cmdline: #{cmdline.inspect}"
      cmdline[(script_index + 1)..]
    end

    def assert_boundary(record, forbidden_in_cmdline:, forbidden_in_environ:)
      cmdline = record.fetch(:cmdline)
      cmdline_blob = cmdline.join("\0")
      forbidden_in_cmdline.each do |secret|
        refute_includes cmdline_blob, secret, "secret leaked into /proc/self/cmdline of #{record[:command]}"
      end
      command_args(record).each do |arg|
        refute_match DurableAssistants::Passbolt::SECRET_FLAG, arg,
          "secret flag #{arg.inspect} appeared in /proc/self/cmdline of #{record[:command]}"
      end

      environ = record.fetch(:environ)
      environ_keys = environ.map { |pair| pair.split("=", 2).first }
      assert_equal ALLOWLISTED_ENV_KEYS, environ_keys.sort,
        "child environment drifted from unsetenv_others allowlist: #{environ_keys.sort.inspect}"
      assert_equal environ_keys.size, environ_keys.uniq.size,
        "duplicate keys in /proc/self/environ"

      environ_blob = environ.join("\0")
      forbidden_in_environ.each do |secret|
        refute_includes environ_blob, secret, "unexpected secret leaked into /proc/self/environ of #{record[:command]}"
      end
    end
end
