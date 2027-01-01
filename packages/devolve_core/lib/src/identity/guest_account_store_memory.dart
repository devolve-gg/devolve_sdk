import 'guest_account_store.dart';

/// VM default: memory (the caller supplies durable storage).
GuestAccountStore defaultGuestAccountStore([Uri? nodeUrl]) =>
    MemoryGuestAccountStore();

GuestAccountStore encryptedBrowserGuestAccountStore({
  Uri? nodeUrl,
  String? passphrase,
}) => throw UnsupportedError(
  'The encrypted browser guest store requires WebCrypto.',
);
