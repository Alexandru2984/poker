import Config

# `mix test` creates, migrates and writes to this database. DATABASE_URL is not used on purpose: with
# .env loaded it names the real one. MIX_TEST_PARTITION gives each CI partition its own database.
test_database_url =
  System.get_env("TEST_DATABASE_URL") ||
    "postgresql://postgres:postgres@localhost/micu_poker_test#{System.get_env("MIX_TEST_PARTITION")}"

unless (URI.parse(test_database_url).path || "") =~ "test" do
  raise "TEST_DATABASE_URL must name a database with \"test\" in its name"
end

config :micu_poker, MicuPoker.Repo,
  url: test_database_url,
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :micu_poker, MicuPokerWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "yAO+nnSYH9NISvLNa20hL/Z6OXJJ30qFniPlSH1+nGk0FF+3h8ID01HqszGi9vQ0",
  server: false

# In test we don't send emails
config :micu_poker, MicuPoker.Mailer, adapter: Swoosh.Adapters.Test

config :micu_poker, room_janitor_enabled: false

# The limiter's ETS table is global, so leaving it on would let unrelated async
# suites drain each other's budgets. Tests that exercise limits switch it on.
config :micu_poker, rate_limiting_enabled: false

# Real logins deliberately cost ~200ms of CPU. Tests only need the algorithm to
# round-trip, so drop the work factor to keep the suite fast.
config :micu_poker, password_iterations: 1_000

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true
