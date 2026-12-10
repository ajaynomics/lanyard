require "test_helper"
require "open3"

# An install's processes share one SECRET_KEY_BASE, so they must share its
# encryption keys (config/initializers/active_record_encryption.rb). Each kind
# is booted here as production boots it, in a process of its own: a Rake task,
# which does not eager-load; the web, from config.ru as Falcon loads it (a
# job process boots the same way, through config/environment); and
# bin/rails runner. Each reads what the ones before it wrote, then writes.
class EncryptionKeyProcessesTest < ActiveSupport::TestCase
  PROBE = <<~'RUBY'
    encryptor = ActiveRecord::Encryption.encryptor
    Dir[File.join(ENV.fetch("SEALED"), "*")].sort.each do |path|
      writer = File.basename(path)
      begin
        puts "READ #{writer}=#{encryptor.decrypt(File.read(path))}"
      rescue ActiveRecord::Encryption::Errors::Base => error
        puts "READ #{writer}=#{error.class.name.demodulize}"
      end
    end
    File.write(File.join(ENV.fetch("SEALED"), ENV.fetch("STEP")), encryptor.encrypt("made-up from #{ENV.fetch("STEP")}"))
  RUBY

  # Made up; in an install they come from `bin/rails db:encryption:init`.
  EXPLICIT = { "ACTIVE_RECORD_ENCRYPTION__PRIMARY_KEY" => "made-up-primary-key", "ACTIVE_RECORD_ENCRYPTION__DETERMINISTIC_KEY" => "made-up-deterministic-key",
               "ACTIVE_RECORD_ENCRYPTION__KEY_DERIVATION_SALT" => "made-up-salt" }.freeze

  # With keys derived from secret_key_base: a credential, and a deterministic value.
  EXPLICIT_WRITER = <<~'RUBY'
    User.create!(oidc_sub: "made-up-derived", link_session: { "marker" => "derived" })
    sealed = ActiveRecord::Encryption::Encryptor.new.encrypt("made-up-sub", cipher_options: { deterministic: true },
      key_provider: ActiveRecord::Encryption::DeterministicKeyProvider.new(ActiveRecord::Encryption.config.deterministic_key))
    User.connection.execute("INSERT INTO users (oidc_sub, created_at, updated_at) VALUES (#{User.connection.quote(sealed)}, datetime(), datetime())")
  RUBY

  # A column read by its exact value, as a later release declares some: not
  # fixed to the oldest key, so it writes with the current one. Without a
  # deterministic key, what was sealed before still reads, and a write or a
  # lookup fails where it is used, with Rails' named error.
  DETERMINISTIC_PROBE = <<~'RUBY'
    probe = Class.new(ApplicationRecord) { self.table_name = "users"; def self.name = "DeterministicProbe"; encrypts :oidc_sub, deterministic: { fixed: false } }
    deterministically = ->(step, &block) do
      block.call
    rescue ActiveRecord::Encryption::Errors::Configuration => error
      puts "READ #{step}=#{error.message}"
    end
  RUBY

  EXPLICIT_READER = DETERMINISTIC_PROBE + <<~'RUBY'
    user = User.find_by!(oidc_sub: "made-up-derived")
    puts "READ derived=#{user.link_session.fetch("marker")}"
    user.update!(link_session: { "marker" => "explicit" })
    sealed = User.connection.select_value("SELECT link_session FROM users WHERE id = #{user.id}")
    provider = ActiveRecord::Encryption::DerivedSecretKeyProvider.new(ENV.fetch("ACTIVE_RECORD_ENCRYPTION__PRIMARY_KEY"))
    puts "READ explicit=#{JSON.parse(ActiveRecord::Encryption::Encryptor.new.decrypt(sealed, key_provider: provider)).fetch("marker")}"
    deterministically.call("write") do
      record = probe.order(:id).last
      puts "READ derived-deterministic=#{record.oidc_sub}"
      record.update!(oidc_sub: "made-up-sub-again")
      sealed = User.connection.select_value("SELECT oidc_sub FROM users WHERE id = #{record.id}")
      provider = ActiveRecord::Encryption::DeterministicKeyProvider.new(ENV.fetch("ACTIVE_RECORD_ENCRYPTION__DETERMINISTIC_KEY"))
      puts "READ explicit-deterministic=#{ActiveRecord::Encryption::Encryptor.new.decrypt(sealed, key_provider: provider)}"
    end
  RUBY

  # Another process finds by exact value what the one before wrote.
  LOOKUP = DETERMINISTIC_PROBE + <<~'RUBY'
    deterministically.call("lookup") { puts "READ found=#{probe.find_by(oidc_sub: "made-up-sub-again")&.oidc_sub}" }
  RUBY

  MISSING = "Missing Active Record encryption credential: active_record_encryption.deterministic_key"

  # Content read by exact value, through the models as an install loads them.
  TWO_KEY_CONTENT = <<~'RUBY'
    step = ->(name, &block) do
      puts "READ #{name}=#{block.call}"
    rescue ActiveRecord::Encryption::Errors::Configuration => error
      puts "READ #{name}=#{error.message}"
    end
    raw = ->(record, column) { record.class.connection.select_value("SELECT #{column} FROM #{record.class.table_name} WHERE id = #{record.id}") }
    user = User.create!(oidc_sub: "made-up-two-keys")
    workspace = Workspace.find(Workspace.insert_all!([ { name: "Synthetic workspace" } ]).first.fetch("id"))
    agent = Agent.find(Agent.insert_all!([ { user_id: user.id, workspace_id: workspace.id, name: "Test agent", email_name: "test-agent",
      model: "local/stand-in", instructions: "Test instructions" } ]).first.fetch("id"))
    step.("phone write") { agent.update!(phone_number: "(202) 555-0123"); raw.(agent, :phone_number) }
    step.("phone find_by") { Agent.find_by(phone_number: "2025550123")&.name }
    step.("title write") { raw.(agent.documents.create!(title: "Private canvas title"), :title) }
    step.("title duplicate") { agent.documents.new(title: "Private canvas title").tap(&:valid?).errors[:title].join }
  RUBY

  test "what a Rake task, the web and bin/rails runner each encrypt, the others decrypt, both ways" do
    Dir.mktmpdir("encryption-key-processes") do |dir|
      probe = File.join(dir, "probe.rb").tap { File.write(it, PROBE) }
      FileUtils.mkdir_p([ File.join(dir, "sealed"), File.join(dir, "rakelib") ])
      File.write(File.join(dir, "rakelib", "probe.rake"), "task(encryption_probe: :environment) { load ENV.fetch(\"PROBE\") }\n")
      kinds = {
        "1-task" => [ "bin/rails", "--rakelibdir", File.join(dir, "rakelib"), "encryption_probe" ],
        "2-web" => [ "-e", 'require "rack"; Rack::Builder.parse_file("config.ru"); load ENV.fetch("PROBE")' ],
        "3-runner" => [ "bin/rails", "runner", probe ],
        "4-task" => [ "bin/rails", "--rakelibdir", File.join(dir, "rakelib"), "encryption_probe" ]
      }

      read = kinds.to_h { |step, command| [ step, boot(dir, step, probe, command) ] }

      assert_equal({ "1-task" => "made-up from 1-task" }, read["2-web"], "the web reads what a Rake task wrote")
      assert_equal({ "1-task" => "made-up from 1-task", "2-web" => "made-up from 2-web" }, read["3-runner"], "runner reads what a Rake task and the web wrote")
      assert_equal({ "1-task" => "made-up from 1-task", "2-web" => "made-up from 2-web", "3-runner" => "made-up from 3-runner" }, read["4-task"],
        "a Rake task reads what the web and runner wrote")
    end
  end

  test "explicit keys encrypt from then on, and what the derived keys sealed before still reads" do
    assert_equal({ "derived" => "derived", "explicit" => "explicit", "derived-deterministic" => "made-up-sub",
      "explicit-deterministic" => "made-up-sub-again", "found" => "made-up-sub-again" }, move_to(EXPLICIT))
  end

  # Rails needs a deterministic key only for a column read by exact value, so
  # an install may hold just these two: it boots, still reads what was sealed
  # deterministically before, and writing or looking up such a column fails
  # where it is used, naming the missing key.
  test "the primary key and salt alone boot and encrypt, and a deterministic column names the key it lacks" do
    assert_equal({ "derived" => "derived", "explicit" => "explicit", "derived-deterministic" => "made-up-sub", "write" => MISSING, "lookup" => MISSING },
      move_to(EXPLICIT.except("ACTIVE_RECORD_ENCRYPTION__DETERMINISTIC_KEY")))
  end

  # Content stays plain without a deterministic key, as before content
  # encryption: the key comes when content is first sealed.
  test "the primary key and salt alone leave deterministic content plain for writes and lookups" do
    two_keys = EXPLICIT.except("ACTIVE_RECORD_ENCRYPTION__DETERMINISTIC_KEY")
    Dir.mktmpdir("encryption-two-keys") do |dir|
      probe = File.join(dir, "content.rb").tap { File.write(it, TWO_KEY_CONTENT) }
      boot(dir, "prepare", probe, %w[ bin/rails db:prepare ], **two_keys)
      assert_equal({ "phone write" => "2025550123", "phone find_by" => "Test agent", "title write" => "Private canvas title",
        "title duplicate" => "has already been taken" }, boot(dir, "content", probe, [ "bin/rails", "runner", probe ], **two_keys))
    end
  end

  test "a primary key without its salt, or a deterministic key alone, stops the boot" do
    Dir.mktmpdir("encryption-partial") do |dir|
      [ %w[ ACTIVE_RECORD_ENCRYPTION__PRIMARY_KEY ], %w[ ACTIVE_RECORD_ENCRYPTION__DETERMINISTIC_KEY ] ].each do |names|
        _, error, status = Open3.capture3(settings(dir, "partial", "").merge(EXPLICIT.slice(*names)), RbConfig.ruby, "bin/rails", "runner", "1", chdir: Rails.root)
        assert_not status.success?, names.inspect
        assert_match "Set the Active Record encryption primary key and key derivation salt together", error
      end
    end
  end

  private
    # Reads under explicit keys what keys derived from secret_key_base wrote, then writes.
    def move_to(explicit)
      Dir.mktmpdir("encryption-explicit") do |dir|
        writer = File.join(dir, "writer.rb").tap { File.write(it, EXPLICIT_WRITER) }
        reader = File.join(dir, "reader.rb").tap { File.write(it, EXPLICIT_READER) }
        lookup = File.join(dir, "lookup.rb").tap { File.write(it, LOOKUP) }
        boot(dir, "prepare", writer, %w[ bin/rails db:prepare ])
        boot(dir, "derived", writer, [ "bin/rails", "runner", writer ])

        boot(dir, "explicit", reader, [ "bin/rails", "runner", reader ], **explicit)
          .merge(boot(dir, "lookup", lookup, [ "bin/rails", "runner", lookup ], **explicit))
      end
    end

    def boot(dir, step, probe, command, **explicit)
      output, error, status = Open3.capture3(settings(dir, step, probe).merge(explicit), RbConfig.ruby, *command, chdir: Rails.root)
      assert status.success?, "#{step}: #{error}\n#{output}"
      output.lines.grep(/\AREAD /).to_h { it.delete_prefix("READ ").chomp.split("=", 2) }
    end

    def settings(dir, step, probe)
      database = ->(name) { "sqlite3:#{File.join(dir, "#{name}.sqlite3")}" }
      { "RAILS_ENV" => "production", "RAILS_LOG_LEVEL" => "warn", "SECRET_KEY_BASE" => "made-up-secret-key-base-shared-by-every-process-0123456789abcdef",
        "SCHEMA" => nil, "DATABASE_URL" => database.("production"), "CACHE_DATABASE_URL" => database.("cache"), "QUEUE_DATABASE_URL" => database.("queue"),
        "CABLE_DATABASE_URL" => database.("cable"), "APP__URL" => "https://install.example.com", "OIDC__ISSUER" => "https://id.example.com",
        "OIDC__CLIENT_ID" => "made-up-client", "OIDC__CLIENT_SECRET" => "made-up-client-secret",
        "PROBE" => probe, "SEALED" => File.join(dir, "sealed"), "STEP" => step }
    end
end
