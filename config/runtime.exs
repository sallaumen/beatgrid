import Config
import Dotenvy

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/beatgrid start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :beatgrid, BeatgridWeb.Endpoint, server: true
end

# 4003 is Beatgrid's reserved port on this machine — other local apps own 4000-4002
# and 4004+. Always open Beatgrid here (`mix phx.server` with no PORT set does),
# so two systems never fight over a socket.
config :beatgrid, BeatgridWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4003"))]

# Soundcharts HTTP adapter credentials, loaded from the (gitignored) .env via Dotenvy
# so no manual `source .env` is needed. `source!/1` is lenient: the .env file does not
# need to exist (prod reads real OS env, where there is no .env), and passing
# `System.get_env()` last means real environment variables win over the file.
#
# Multiple accounts enable automatic failover across limited free quotas: calls go
# to the first account that still has quota; when it runs out, the next takes over
# (see Beatgrid.Soundcharts.Accounts). Add a 2nd account by setting SOUNDCHARTS_APP_ID_2
# + SOUNDCHARTS_API_KEY_2 in the .env. Accounts missing credentials are ignored, so an
# unset 2nd account is simply skipped.
#
# Skipped in :test — the suite uses the Mox adapter and config/test.exs supplies its
# own (mock) Soundcharts config; we don't want tests reading the developer's real .env.
if config_env() != :test do
  source!([".env", System.get_env()])

  config :beatgrid, Beatgrid.Soundcharts.Http,
    base_url: env!("SOUNDCHARTS_BASE_URL", :string, "https://customer.api.soundcharts.com"),
    accounts: [
      %{
        id: "1",
        app_id: env!("SOUNDCHARTS_APP_ID", :string, nil),
        api_key: env!("SOUNDCHARTS_API_KEY", :string, nil)
      },
      %{
        id: "2",
        app_id: env!("SOUNDCHARTS_APP_ID_2", :string, nil),
        api_key: env!("SOUNDCHARTS_API_KEY_2", :string, nil)
      }
    ]

  config :beatgrid, Beatgrid.Audio.WhisperCli,
    executable: env!("BEATGRID_WHISPER_EXECUTABLE", :string, "whisper-cli"),
    model: env!("BEATGRID_WHISPER_MODEL", :string, nil)

  config :beatgrid, Beatgrid.Recognition.Audd, api_token: env!("AUDD_API_TOKEN", :string, nil)
end

# Tests read only their own optional overrides, never the developer's API credentials.
if config_env() == :test do
  source!([".env.test", Map.take(System.get_env(), ["BEATGRID_DB_PORT"])])
end

if config_env() in [:dev, :test] do
  config :beatgrid, Beatgrid.Repo, port: env!("BEATGRID_DB_PORT", :integer, 5434)
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :beatgrid, Beatgrid.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :beatgrid, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :beatgrid, BeatgridWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  if System.get_env("BEATGRID_DESKTOP") == "1" do
    port = String.to_integer(System.fetch_env!("PORT"))
    config :beatgrid, :library_root, System.fetch_env!("BEATGRID_MUSIC")

    config :beatgrid, BeatgridWeb.Endpoint,
      url: [host: "localhost", port: port, scheme: "http"],
      http: [ip: {127, 0, 0, 1}, port: port]
  end

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :beatgrid, BeatgridWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :beatgrid, BeatgridWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
