import Config

# SSL redirects and HSTS are applied at runtime by NaradaWeb.Plugs.ForceSSL,
# controlled by NARADA_FORCE_SSL (default true; /health is excluded).

# Do not print debug messages in production
config :logger, level: :info

# Runtime production configuration, including reading
# of environment variables, is done on config/runtime.exs.
