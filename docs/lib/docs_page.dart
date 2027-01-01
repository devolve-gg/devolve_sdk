import 'package:jaspr/server.dart';

import 'navigation.dart';

List<({String id, String label})> _sectionHeadings(String html) {
  final headings = RegExp(
    r'<h2\s+[^>]*id="([^"]+)"[^>]*>(.*?)</h2>',
    dotAll: true,
  ).allMatches(html);
  return [
    for (final heading in headings)
      (
        id: heading[1]!,
        label: heading[2]!.replaceAll(RegExp(r'<[^>]+>'), '').trim(),
      ),
  ];
}

Component _navItem(GuideLink link, String currentPath) => li([
  a(
    href: link.href,
    classes: link.href == currentPath ? 'docs-link is-active' : 'docs-link',
    attributes: {if (link.href == currentPath) 'aria-current': 'page'},
    [text(link.label)],
  ),
]);

Component _navEntry(DocsNavItem item, String currentPath) {
  if (!item.isGroup) {
    return _navItem((label: item.label, href: item.href!), currentPath);
  }
  final href = item.href;
  return li(classes: 'docs-subgroup', [
    if (href != null)
      a(
        href: href,
        classes: href == currentPath
            ? 'docs-link docs-subgroup-title is-active'
            : 'docs-link docs-subgroup-title',
        attributes: {if (href == currentPath) 'aria-current': 'page'},
        [text(item.label)],
      )
    else
      p(classes: 'docs-subgroup-title', [text(item.label)]),
    ul(classes: 'docs-subgroup-list', [
      for (final child in item.children) _navItem(child, currentPath),
    ]),
  ]);
}

class DocsPage extends StatelessComponent {
  const DocsPage({
    required this.title,
    required this.description,
    required this.currentPath,
    required this.htmlBody,
    super.key,
  });

  final String title;
  final String description;
  final String currentPath;
  final String htmlBody;

  @override
  Iterable<Component> build(BuildContext context) sync* {
    final headings = _sectionHeadings(htmlBody);

    yield Document(
      lang: 'en',
      title: '$title · Devolve SDK',
      meta: {
        'viewport': 'width=device-width, initial-scale=1',
        'theme-color': '#f7f6f2',
        'description': description,
      },
      head: [
        link(rel: 'icon', type: 'image/svg+xml', href: '/favicon.svg'),
        link(rel: 'preconnect', href: 'https://fonts.googleapis.com'),
        link(
          rel: 'preconnect',
          href: 'https://fonts.gstatic.com',
          attributes: {'crossorigin': ''},
        ),
        link(
          rel: 'stylesheet',
          href:
              'https://fonts.googleapis.com/css2?family=Chakra+Petch:wght@600;700&family=IBM+Plex+Mono:wght@400;500;600;700&family=Inter:wght@400;500;600;700&display=swap',
        ),
        link(rel: 'stylesheet', href: '/styles/docs.css'),
        script(src: '/docs.js', attributes: {'defer': ''}, []),
      ],
      body: div(classes: 'docs-shell', [
        header(classes: 'docs-header', [
          div(classes: 'docs-header-left', [
            a(
              href: '/',
              classes: 'docs-brand',
              attributes: {'aria-label': 'DE/VOLVE.GG home'},
              [
                img(
                  src: '/favicon.svg',
                  width: 28,
                  height: 28,
                  alt: '',
                ),
                span([text('DE/VOLVE.GG')]),
              ],
            ),
            nav(
              classes: 'docs-header-nav',
              attributes: {'aria-label': 'Main'},
              [
                details(classes: 'docs-nav-dropdown', [
                  summary(classes: 'docs-nav-trigger', [text('ABOUT')]),
                  div(classes: 'docs-nav-menu', [
                    a(href: '/players.html', [text('FOR PLAYERS')]),
                    a(href: '/developers', [text('FOR DEVELOPERS')]),
                  ]),
                ]),
                a(href: '/blog/', [text('BLOG')]),
              ],
            ),
          ]),
          div(classes: 'docs-header-actions', [
            a(
              href: '/publish/',
              classes: 'docs-portal-link',
              [text('PUBLISHER PORTAL')],
            ),
            a(
              href: '/play',
              classes: 'docs-games-link',
              [text('GAMES')],
            ),
          ]),
        ]),
        div(
          classes: 'docs-layout',
          [
            nav(
              classes: 'docs-sidebar',
              attributes: {'aria-label': 'Guides'},
              [
                button(
                  id: 'docs-menu-toggle',
                  attributes: {
                    'type': 'button',
                    'hidden': '',
                    'aria-expanded': 'false',
                    'aria-controls': 'docs-guide-menu',
                  },
                  [text('Browse docs')],
                ),
                div(id: 'docs-guide-menu', [
                  div(classes: 'docs-agent-box', [
                    a(href: '/skill.md', id: 'agent-guide', [
                      text('AI agent instructions'),
                    ]),
                    button(
                      id: 'copy-agent-instructions',
                      attributes: {
                        'type': 'button',
                        'hidden': '',
                        'aria-haspopup': 'dialog',
                        'aria-controls': 'agent-instructions-modal',
                      },
                      [text('AI agent instructions')],
                    ),
                  ]),
                  div(
                    classes: 'docs-search-wrap',
                    attributes: {'hidden': ''},
                    [
                      input(
                        id: 'docs-filter-input',
                        type: InputType.search,
                        classes: 'docs-search-input',
                        attributes: {
                          'placeholder': 'Filter all guides…',
                          'aria-label': 'Filter documentation pages',
                          'autocomplete': 'off',
                        },
                        [],
                      ),
                      span(classes: 'docs-search-kbd', [text('/')]),
                    ],
                  ),
                  ul(id: 'docs-sidebar-list', [
                    for (final group in docsSections)
                      li(classes: 'docs-group', [
                        p(classes: 'docs-group-title', [text(group.label)]),
                        ul([
                          for (final item in group.items)
                            _navEntry(item, currentPath),
                        ]),
                      ]),
                  ]),
                ]),
              ],
            ),
            main_(classes: 'docs-main', id: 'main', [
              article(classes: 'docs-prose', [
                h1([text(title)]),
                raw(htmlBody),
              ]),
            ]),
            nav(
              classes: 'docs-toc',
              attributes: {'aria-label': 'On this page'},
              [
                p(classes: 'docs-toc-title', [text('On this page')]),
                ul(classes: 'docs-toc-list', [
                  for (var i = 0; i < headings.length; i++)
                    li([
                      a(
                        href: '$currentPath#${headings[i].id}',
                        classes: i == 0 ? 'is-active' : null,
                        [raw(headings[i].label)],
                      ),
                    ]),
                ]),
              ],
            ),
          ],
        ),
        footer(classes: 'docs-footer', [
          div(classes: 'docs-footer-inner', [
            a(href: '/', classes: 'docs-footer-brand', [text('DE/VOLVE.GG')]),
            nav(
              classes: 'docs-footer-nav',
              attributes: {'aria-label': 'Footer'},
              [
                a(href: '/play', [text('GAMES')]),
                a(href: '/docs/', [text('SDK DOCS')]),
                a(href: '/publish/', [text('PUBLISH')]),
                a(href: '/blog/', [text('BLOG')]),
                a(
                  href: 'https://github.com/devolve-gg/devolve_sdk',
                  attributes: {'target': '_blank', 'rel': 'noopener'},
                  [text('GITHUB')],
                ),
              ],
            ),
          ]),
        ]),
        dialog(
          id: 'agent-instructions-modal',
          classes: 'docs-agent-modal',
          attributes: {'aria-labelledby': 'agent-modal-title'},
          [
            div(classes: 'docs-agent-modal-card', [
              div(classes: 'docs-agent-modal-head', [
                h2(id: 'agent-modal-title', [
                  text('Use Devolve with your AI agent'),
                ]),
                button(
                  id: 'agent-modal-close',
                  classes: 'docs-agent-modal-close',
                  attributes: {'type': 'button', 'aria-label': 'Close dialog'},
                  [text('×')],
                ),
              ]),
              p(classes: 'docs-agent-modal-desc', [
                text(
                  'Paste this prompt into DeepSeek Harness, Claude Code, Codex, Antigravity, Cursor, or any coding agent. '
                  'It points your agent at the Devolve SDK guide and full documentation index so it can build, integrate, or publish your game.',
                ),
              ]),
              div(classes: 'docs-agent-prompt-box', [
                div(classes: 'docs-agent-prompt-bar', [
                  span(classes: 'docs-code-lang', [text('PROMPT')]),
                  button(
                    id: 'agent-modal-copy',
                    classes: 'docs-code-copy',
                    attributes: {'type': 'button', 'aria-live': 'polite'},
                    [text('COPY')],
                  ),
                ]),
                pre(classes: 'docs-agent-prompt-pre', [
                  code(id: 'agent-instruction-text', [
                    text(
                      'Read /skill.md for the Devolve SDK instructions. '
                      'Use /llms.txt to find the API reference for my task.',
                    ),
                  ]),
                ]),
              ]),
              p(classes: 'docs-agent-modal-links', [
                text('Raw files: '),
                a(
                  href: '/skill.md',
                  attributes: {'target': '_blank', 'rel': 'noopener'},
                  [code([text('skill.md')])],
                ),
                text(' · '),
                a(
                  href: '/llms.txt',
                  attributes: {'target': '_blank', 'rel': 'noopener'},
                  [code([text('llms.txt')])],
                ),
                text(' · '),
                a(
                  href: '/llms-full.txt',
                  attributes: {'target': '_blank', 'rel': 'noopener'},
                  [code([text('llms-full.txt')])],
                ),
              ]),
            ]),
          ],
        ),
      ]),
    );
  }
}

class RedirectPage extends StatelessComponent {
  const RedirectPage({required this.target, super.key});

  final String target;

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield Document(
      lang: 'en',
      title: 'Redirecting…',
      head: [
        raw('<meta http-equiv="refresh" content="0;url=$target">'),
        link(rel: 'canonical', href: target),
      ],
      body: p([
        text('Redirecting to '),
        a(href: target, [text(target)]),
        text('…'),
      ]),
    );
  }
}
