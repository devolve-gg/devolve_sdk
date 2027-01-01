/// Shared identifiers for the player session exchange.
library;

const playerSessionMethod = 'gg.devolve.auth.createSession';
const playerOAuthCallbackPath = '/oauth/callback';
const playerSessionService = '#devolve';

/// Repository grants shared by public and confidential player OAuth clients.
List<String> playerRepositoryScopes(Iterable<String> collections) => [
  'atproto',
  for (final collection in {'gg.devolve.world', ...collections})
    'repo:$collection',
  'blob:*/*',
];

/// The DID for a host's well-known DID document.
String appViewDid(Uri origin) =>
    'did:web:${Uri.encodeComponent(origin.authority)}';

String playerSessionAudience(Uri appView) =>
    '${appViewDid(appView)}$playerSessionService';

String playerSessionScope(Uri appView) =>
    'rpc:$playerSessionMethod?aud=${playerSessionAudience(appView).replaceAll('%', '%25').replaceAll('#', '%23')}';
