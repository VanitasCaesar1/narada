import Config

# The harness reads the load machine's CPU only.
config :os_mon, start_memsup: false, start_disksup: false
