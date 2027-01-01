# Devolve AT Protocol blobs

A portable Dart library shared by the game SDK and publishing tools. `fileCid` computes the raw SHA-256 CID. `uploadBlob` accepts a caller-owned HTTP client and a PDS origin and verifies the returned blob descriptor. Pass the MIME type for typed uploads. Generic build files may use a type detected by the PDS.

The caller supplies authentication, owns the HTTP client and decides how to handle retries. This package has no dependency on gameplay, CLI state or native storage.
