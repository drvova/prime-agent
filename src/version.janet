# The product version (pa-cli's crate version): what `--version` prints, the
# release archive is named after, telemetry stamps on every event and the
# daemon's welcome names. Its own module so the CLI registry and telemetry
# both read it without telemetry depending on the CLI.

(def version "The product version this port tracks." "0.10.3")
