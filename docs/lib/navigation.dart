typedef GuideLink = ({String label, String href});

class DocsNavItem {
  const DocsNavItem.link(this.label, this.href) : children = const [];

  const DocsNavItem.group(this.label, this.children, {this.href});

  final String label;
  final String? href;
  final List<GuideLink> children;

  bool get isGroup => children.isNotEmpty;
}

class DocsSection {
  const DocsSection(this.label, this.items, {this.related = const []});

  final String label;
  final List<DocsNavItem> items;

  /// Guides linked from articles and included in the full documentation export.
  final List<GuideLink> related;

  /// All flattened navigation links in display order (for agent exports & checks).
  Iterable<GuideLink> get links sync* {
    for (final item in items) {
      if (item.href case final href?) {
        yield (label: item.label, href: href);
      }
      yield* item.children;
    }
  }
}

const docsSections = [
  DocsSection('Key Concepts', [
    DocsNavItem.link('What is Devolve?', '/docs/'),
    DocsNavItem.link('Devolve SDK', '/docs/sdk/'),
    DocsNavItem.link('Worlds', '/docs/worlds/'),
  ]),
  DocsSection('Publish a game', [
    DocsNavItem.link('Publish your first game', '/docs/game-publishing/'),
    DocsNavItem.link('Publisher CLI & devolve.json', '/docs/publisher-cli/'),
  ]),
  DocsSection('Devolve SDK', [
    DocsNavItem.link('Authenticating', '/docs/accounts/'),
    DocsNavItem.link('Creating & Joining Worlds', '/docs/creating-worlds/'),
    DocsNavItem.link('World State', '/docs/updating-world-state/'),
    DocsNavItem.link('Player content', '/docs/player-content/'),
    DocsNavItem.link('Player agents & harnesses', '/docs/player-agents/'),
    DocsNavItem.link('Animations', '/docs/animations/'),
    DocsNavItem.group(
      'Multiplayer',
      [
        (label: 'Relay', href: '/docs/relay/'),
        (label: 'Physics', href: '/docs/realtime-physics/'),
        (label: 'Custom WebAssembly', href: '/docs/custom-wasm/'),
      ],
      href: '/docs/multiplayer/',
    ),
    DocsNavItem.link('Chess walkthrough', '/docs/chess-walkthrough/'),
    DocsNavItem.link('MMORPG walkthrough', '/docs/mmorpg-walkthrough/'),
  ]),
  // Unpublished while self-hosting docs are parked in docs/content/_self-hosting/:
  // DocsSection('Self-host Devolve', [
  //   DocsNavItem.link('Self-hosting guide', '/docs/self-hosting/'),
  //   DocsNavItem.link('World runtime', '/docs/world-runtime/'),
  // ]),
  DocsSection('Reference', [
    DocsNavItem.link('Managed limits & quotas', '/docs/limits/'),
    DocsNavItem.link('Games hub & catalog', '/docs/games-hub/'),
    DocsNavItem.link('Wasm worker ABI', '/docs/worker-abi/'),
    DocsNavItem.link('Animation format & limits', '/docs/animation-format/'),
    DocsNavItem.link('Identity & credential custody', '/docs/identity/'),
    DocsNavItem.link('Glossary', '/docs/glossary/'),
    DocsNavItem.link('Licensing', '/docs/licensing/'),
  ]),
];
