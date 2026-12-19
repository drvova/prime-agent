# shipd

Ships report bundles to object storage.

- `uploader/`: the upload client and its retry policy
- `config/`: configuration (TOML) and its loader
- `scripts/`: operational helpers

Failed uploads are retried; by default the uploader retries 3 times.
