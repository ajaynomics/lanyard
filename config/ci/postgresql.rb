abort "Use a separate PostgreSQL schema path for CI" unless ENV["SCHEMA"] == "db/postgresql_ci_schema.rb"

CI.run("PostgreSQL CI", "Running the full Rails suite") do
  step "Check the PostgreSQL test configuration", "bin/rails", "runner", <<~RUBY
    db = ActiveRecord::Base.connection_db_config
    abort "Expected a PostgreSQL test database" unless Rails.env.test? &&
      db.adapter == "postgresql" && db.database.to_s.end_with?("_test")
  RUBY
  abort unless success?

  step "Migrate PostgreSQL test database", "bin/rails", "db:create", "db:migrate"
  abort unless success?

  step "Tests: Rails", "bin/rails test --verbose"
end
