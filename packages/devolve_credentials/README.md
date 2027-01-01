# Devolve CLI credentials

The publisher and operator tools use separate native keys. Each credential is an AES-256-GCM envelope bound to the application and a purpose such as the session filename or the operator context and origin. Only ciphertext goes in session files and SQLite. The local `credential-key-id` identifies a randomly named item in the OS credential store.

Create a `CredentialVault` for a private state directory and keep its application name stable. Call `seal` before a transactional write and `open` with the same purpose on read. Each CLI handles migration and remote session revocation. See [session storage](../../apps/publisher_cli/README.md#session-storage) for platform requirements and headless configuration.
