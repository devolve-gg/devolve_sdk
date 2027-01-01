import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

void main() {
  _highlightJsonBlocks();
  _wireCodeTabs();
  _wireStandaloneCodeBlocks();
  _wireAgentCopyButton();
  _wireSidebarFilter();
  _wireTocScrollspy();
  _wireNavDropdowns();
}

typedef _TabSpec = ({String group, String key, String title});

_TabSpec? _tabSpecForHeading(web.Element el) {
  final tag = el.tagName.toLowerCase();
  if (tag != 'h3' && tag != 'h4') return null;
  final label = (el.textContent ?? '').trim().toLowerCase();
  return switch (label) {
    'dart' || 'dart example' => (group: 'lang', key: 'dart', title: 'Dart'),
    'typescript' || 'typescript example' => (
      group: 'lang',
      key: 'ts',
      title: 'TypeScript',
    ),
    'macos / linux' || 'macos & linux' || 'macos/linux' => (
      group: 'os',
      key: 'unix',
      title: 'macOS / Linux',
    ),
    'windows' || 'windows (powershell)' || 'powershell' => (
      group: 'os',
      key: 'win',
      title: 'Windows (PowerShell)',
    ),
    _ => null,
  };
}

String _displayLangForCode(web.Element code) {
  final cls = code.className;
  final match = RegExp(r'language-([\w-]+)').firstMatch(cls);
  final raw = (match?.group(1) ?? '').toLowerCase();
  return switch (raw) {
    'dart' => 'Dart',
    'ts' || 'typescript' => 'TypeScript',
    'js' || 'javascript' => 'JavaScript',
    'sh' || 'bash' || 'shell' || 'zsh' || 'console' => 'Terminal',
    'ps1' || 'powershell' => 'PowerShell',
    'json' || 'jsonc' => 'JSON',
    'rust' || 'rs' => 'Rust',
    'yaml' || 'yml' => 'YAML',
    'toml' => 'TOML',
    'c' || 'h' => 'C',
    'cpp' || 'cc' => 'C++',
    'html' => 'HTML',
    'css' => 'CSS',
    'http' => 'HTTP',
    'sql' => 'SQL',
    '' || 'text' || 'txt' || 'plain' => '',
    _ => raw.toUpperCase(),
  };
}

web.HTMLButtonElement _createCopyButton(String Function() readCode) {
  final button =
      web.document.createElement('button') as web.HTMLButtonElement
        ..type = 'button'
        ..className = 'docs-code-copy'
        ..textContent = 'Copy';
  button.setAttribute('aria-label', 'Copy code');

  Timer? resetLabel;
  button.onClick.listen((_) async {
    final text = readCode().replaceFirst(RegExp(r'\r?\n$'), '');
    try {
      await web.window.navigator.clipboard.writeText(text).toDart;
      button.textContent = 'Copied';
      button.classList.add('is-copied');
      resetLabel?.cancel();
      resetLabel = Timer(const Duration(seconds: 2), () {
        button.textContent = 'Copy';
        button.classList.remove('is-copied');
      });
    } catch (_) {}
  });
  return button;
}

void _highlightJsonBlocks() {
  final nodes = web.document.querySelectorAll(
    '.docs-prose pre > code.language-json, .docs-prose pre > code.language-jsonc',
  );
  final numPattern = RegExp(r'^-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?');
  final kwPattern = RegExp(r'^(?:true|false|null)\b');

  for (var idx = 0; idx < nodes.length; idx++) {
    final code = nodes.item(idx) as web.HTMLElement?;
    if (code == null || code.querySelector('span') != null) continue;
    final src = code.textContent ?? '';
    if (src.isEmpty) continue;

    final frag = web.document.createDocumentFragment();
    final plain = StringBuffer();
    void flushPlain() {
      if (plain.isEmpty) return;
      frag.appendChild(web.document.createTextNode(plain.toString()));
      plain.clear();
    }

    void emitSpan(String cls, String value) {
      flushPlain();
      final span =
          web.document.createElement('span') as web.HTMLSpanElement
            ..className = cls
            ..textContent = value;
      frag.appendChild(span);
    }

    var i = 0;
    while (i < src.length) {
      final ch = src[i];
      if (ch == '"') {
        var j = i + 1;
        while (j < src.length) {
          if (src[j] == r'\' && j + 1 < src.length) {
            j += 2;
            continue;
          }
          if (src[j] == '"') {
            j++;
            break;
          }
          if (src[j] == '\n') break;
          j++;
        }
        var k = j;
        while (k < src.length && (src[k] == ' ' || src[k] == '\t')) {
          k++;
        }
        final isKey = k < src.length && src[k] == ':';
        emitSpan(isKey ? 'tok-prop' : 'tok-str', src.substring(i, j));
        i = j;
        continue;
      }

      final rest = src.substring(i);
      if (rest.startsWith('//')) {
        final nl = src.indexOf('\n', i);
        final stop = nl == -1 ? src.length : nl;
        emitSpan('tok-cmt', src.substring(i, stop));
        i = stop;
        continue;
      }

      final numMatch = numPattern.firstMatch(rest);
      if (numMatch != null) {
        final token = numMatch[0]!;
        emitSpan('tok-num', token);
        i += token.length;
        continue;
      }

      final kwMatch = kwPattern.firstMatch(rest);
      if (kwMatch != null) {
        final token = kwMatch[0]!;
        emitSpan('tok-kw', token);
        i += token.length;
        continue;
      }

      if ('{}[],:'.contains(ch)) {
        emitSpan('tok-punct', ch);
        i++;
        continue;
      }

      plain.write(ch);
      i++;
    }
    flushPlain();
    code.textContent = '';
    code.appendChild(frag);
  }
}

void _wireCodeTabs() {
  final prose = web.document.querySelector('.docs-prose');
  if (prose == null) return;

  var defaultOs = 'unix';
  try {
    if (web.window.navigator.userAgent.toLowerCase().contains('win')) {
      defaultOs = 'win';
    }
  } catch (_) {}

  final storageKeys = <String, String>{
    'lang': 'devolve-docs-lang',
    'os': 'devolve-docs-os',
  };
  final allowedKeys = <String, List<(String, String)>>{
    'lang': const [('dart', 'Dart'), ('ts', 'TypeScript')],
    'os': const [('unix', 'macOS / Linux'), ('win', 'Windows (PowerShell)')],
  };
  final preferred = <String, String>{'lang': 'dart', 'os': defaultOs};

  for (final entry in storageKeys.entries) {
    try {
      final saved = web.window.localStorage.getItem(entry.value);
      final valid = allowedKeys[entry.key]!.any((item) => item.$1 == saved);
      if (saved != null && valid) preferred[entry.key] = saved;
    } catch (_) {}
  }

  final syncCallbacks = <String, List<void Function(String)>>{
    'lang': [],
    'os': [],
  };
  void selectGroup(String group, String key, {web.HTMLElement? anchor}) {
    final beforeTop = anchor?.getBoundingClientRect().top;
    preferred[group] = key;
    try {
      web.window.localStorage.setItem(storageKeys[group]!, key);
    } catch (_) {}
    for (final apply in syncCallbacks[group]!) {
      apply(key);
    }
    if (anchor != null && beforeTop != null) {
      final delta = anchor.getBoundingClientRect().top - beforeTop;
      if (delta.abs() > 1) {
        web.window.scrollBy(0.toJS, delta);
      }
    }
  }

  final headings = prose.querySelectorAll('h3, h4');
  final consumed = <web.Element>{};

  for (var i = 0; i < headings.length; i++) {
    final firstHeading = headings.item(i) as web.HTMLElement?;
    if (firstHeading == null || consumed.contains(firstHeading)) continue;
    final firstSpec = _tabSpecForHeading(firstHeading);
    if (firstSpec == null) continue;

    final firstPre = firstHeading.nextElementSibling;
    if (firstPre == null || firstPre.tagName.toLowerCase() != 'pre') continue;

    final secondHeading = firstPre.nextElementSibling as web.HTMLElement?;
    if (secondHeading == null ||
        secondHeading.tagName != firstHeading.tagName) {
      continue;
    }
    final secondSpec = _tabSpecForHeading(secondHeading);
    if (secondSpec == null ||
        secondSpec.group != firstSpec.group ||
        secondSpec.key == firstSpec.key) {
      continue;
    }

    final secondPre = secondHeading.nextElementSibling;
    if (secondPre == null || secondPre.tagName.toLowerCase() != 'pre') continue;

    consumed
      ..add(firstHeading)
      ..add(secondHeading);

    final group = firstSpec.group;
    final order = allowedKeys[group]!;

    final wrapper =
        web.document.createElement('div') as web.HTMLDivElement
          ..className = 'docs-code-tabs';
    final bar =
        web.document.createElement('div') as web.HTMLDivElement
          ..className = 'docs-tab-bar';
    final tabList =
        web.document.createElement('div') as web.HTMLDivElement
          ..className = 'docs-tab-list';
    tabList.setAttribute('role', 'tablist');

    final panels = <String, web.Element>{
      firstSpec.key: firstPre,
      secondSpec.key: secondPre,
    };
    final buttons = <String, web.HTMLButtonElement>{};
    var activeKey = preferred[group]!;

    for (final entry in order) {
      final (key, title) = entry;
      if (!panels.containsKey(key)) continue;
      final btn =
          web.document.createElement('button') as web.HTMLButtonElement
            ..type = 'button'
            ..className = 'docs-tab-btn'
            ..textContent = title;
      btn.setAttribute('role', 'tab');
      btn.setAttribute('data-lang', key);
      btn.onClick.listen((_) => selectGroup(group, key, anchor: bar));
      buttons[key] = btn;
      tabList.appendChild(btn);
    }

    bar.appendChild(tabList);
    bar.appendChild(
      _createCopyButton(() {
        final panel = panels[activeKey] ?? panels.values.first;
        return panel.querySelector('code')?.textContent ??
            panel.textContent ??
            '';
      }),
    );

    firstHeading.parentNode?.insertBefore(wrapper, firstHeading);
    firstHeading.setAttribute('hidden', '');
    secondHeading.setAttribute('hidden', '');
    wrapper.appendChild(bar);
    for (final (key, _) in order) {
      if (panels[key] case final panel?) wrapper.appendChild(panel);
    }

    void apply(String active) {
      activeKey = panels.containsKey(active) ? active : panels.keys.first;
      for (final entry in panels.entries) {
        final selected = entry.key == activeKey;
        entry.value.toggleAttribute('hidden', !selected);
        buttons[entry.key]?.setAttribute(
          'aria-selected',
          selected ? 'true' : 'false',
        );
      }
    }

    syncCallbacks[group]!.add(apply);
    apply(preferred[group]!);
  }
}

void _wireStandaloneCodeBlocks() {
  final blocks = web.document.querySelectorAll('.docs-prose pre');
  for (var i = 0; i < blocks.length; i++) {
    final pre = blocks.item(i) as web.HTMLElement?;
    final code = pre?.querySelector('code');
    if (pre == null || code == null) continue;
    final parent = pre.parentElement;
    if (parent != null &&
        (parent.classList.contains('docs-code-tabs') ||
            parent.classList.contains('docs-code-block'))) {
      continue;
    }

    final wrapper =
        web.document.createElement('div') as web.HTMLDivElement
          ..className = 'docs-code-block';
    final bar =
        web.document.createElement('div') as web.HTMLDivElement
          ..className = 'docs-code-bar';
    final langLabel =
        web.document.createElement('span') as web.HTMLSpanElement
          ..className = 'docs-code-lang'
          ..textContent = _displayLangForCode(code);

    bar.appendChild(langLabel);
    bar.appendChild(_createCopyButton(() => code.textContent ?? ''));

    pre.parentNode?.insertBefore(wrapper, pre);
    wrapper.appendChild(bar);
    wrapper.appendChild(pre);
  }
}

void _wireAgentCopyButton() {
  final trigger =
      web.document.querySelector('#copy-agent-instructions')
          as web.HTMLButtonElement?;
  final guide =
      web.document.querySelector('#agent-guide') as web.HTMLAnchorElement?;
  final modal =
      web.document.querySelector('#agent-instructions-modal')
          as web.HTMLDialogElement?;
  final closeBtn =
      web.document.querySelector('#agent-modal-close')
          as web.HTMLButtonElement?;
  final copyBtn =
      web.document.querySelector('#agent-modal-copy')
          as web.HTMLButtonElement?;
  final promptCode =
      web.document.querySelector('#agent-instruction-text') as web.HTMLElement?;
  if (trigger == null || guide == null || modal == null || copyBtn == null) {
    return;
  }

  final index = Uri.parse(guide.href).resolve('/llms.txt');
  final instruction =
      'Read ${guide.href} for the Devolve SDK instructions.\n'
      'Use $index to find the API reference for my task.';
  if (promptCode != null) {
    promptCode.textContent = instruction;
  }

  trigger.onClick.listen((_) {
    if (!modal.open) modal.showModal();
  });

  closeBtn?.onClick.listen((_) {
    if (modal.open) modal.close();
  });

  modal.onClick.listen((web.MouseEvent event) {
    if (event.target == modal && modal.open) {
      modal.close();
    }
  });

  final copyLabel = copyBtn.textContent ?? 'COPY';
  Timer? resetLabel;
  copyBtn.onClick.listen((_) async {
    try {
      await web.window.navigator.clipboard.writeText(instruction).toDart;
      copyBtn.textContent = 'COPIED';
      copyBtn.classList.add('is-copied');
      resetLabel?.cancel();
      resetLabel = Timer(const Duration(seconds: 2), () {
        copyBtn.textContent = copyLabel;
        copyBtn.classList.remove('is-copied');
      });
    } catch (_) {
      web.window.prompt(
        'Copy these instructions into your coding agent',
        instruction,
      );
    }
  });

  trigger.removeAttribute('hidden');
  guide.setAttribute('hidden', '');
}

void _wireSidebarFilter() {
  final input =
      web.document.querySelector('#docs-filter-input') as web.HTMLInputElement?;
  final list = web.document.querySelector('#docs-sidebar-list');
  final toggle =
      web.document.querySelector('#docs-menu-toggle') as web.HTMLButtonElement?;
  if (input == null || list == null || toggle == null) return;

  toggle.onClick.listen((_) {
    final expanded = toggle.getAttribute('aria-expanded') == 'true';
    toggle.setAttribute('aria-expanded', (!expanded).toString());
  });
  toggle.removeAttribute('hidden');
  input.parentElement?.removeAttribute('hidden');

  void applyFilter() {
    final query = input.value.trim().toLowerCase();
    final groups = list.querySelectorAll('.docs-group');
    for (var i = 0; i < groups.length; i++) {
      final group = groups.item(i) as web.HTMLElement;
      final label = group.querySelector('.docs-group-title')!.textContent!;
      final showGroup = label.toLowerCase().contains(query);
      final items = group.querySelectorAll(':scope > ul > li');
      var hasMatch = false;
      for (var j = 0; j < items.length; j++) {
        final item = items.item(j) as web.HTMLElement;
        if (item.classList.contains('docs-subgroup')) {
          final subTitle =
              item.querySelector('.docs-subgroup-title')?.textContent ?? '';
          final showSub = showGroup || subTitle.toLowerCase().contains(query);
          final children = item.querySelectorAll('.docs-subgroup-list > li');
          var subHasMatch = false;
          for (var k = 0; k < children.length; k++) {
            final child = children.item(k) as web.HTMLElement;
            final childMatches =
                showSub || child.textContent!.toLowerCase().contains(query);
            child.toggleAttribute('hidden', !childMatches);
            subHasMatch = subHasMatch || childMatches;
          }
          item.toggleAttribute('hidden', !subHasMatch);
          hasMatch = hasMatch || subHasMatch;
        } else {
          final matches =
              showGroup || item.textContent!.toLowerCase().contains(query);
          item.toggleAttribute('hidden', !matches);
          hasMatch = hasMatch || matches;
        }
      }
      group.toggleAttribute('hidden', !hasMatch);
    }
  }

  input.onInput.listen((_) => applyFilter());

  web.window.onKeyDown.listen((web.KeyboardEvent event) {
    if (web.document.querySelector('dialog[open]') != null) return;
    final activeTag = web.document.activeElement?.tagName.toLowerCase();
    final isTyping =
        activeTag == 'input' ||
        activeTag == 'textarea' ||
        activeTag == 'select';
    final filterShortcut =
        (!isTyping && event.key == '/') ||
        ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() == 'k');
    if (filterShortcut) {
      event.preventDefault();
      if (toggle.offsetWidth > 0) toggle.setAttribute('aria-expanded', 'true');
      input.focus();
    } else if (event.key == 'Escape' &&
        toggle.parentElement!.contains(web.document.activeElement)) {
      input.value = '';
      applyFilter();
      if (toggle.offsetWidth > 0) {
        toggle.setAttribute('aria-expanded', 'false');
        toggle.focus();
      } else {
        input.blur();
      }
    }
  });
}

void _wireTocScrollspy() {
  final links = web.document.querySelectorAll('.docs-toc-list a');
  if (links.length == 0) return;

  final entries = <(web.HTMLAnchorElement, web.HTMLElement)>[];
  for (var i = 0; i < links.length; i++) {
    final link = links.item(i) as web.HTMLAnchorElement?;
    if (link == null) continue;
    final hash = Uri.tryParse(link.href)?.fragment ?? '';
    if (hash.isEmpty) continue;
    final target = web.document.getElementById(hash) as web.HTMLElement?;
    if (target != null) entries.add((link, target));
  }
  if (entries.isEmpty) return;

  void update() {
    var activeIndex = 0;
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].$2.getBoundingClientRect().top <= 116) {
        activeIndex = i;
      }
    }
    for (var i = 0; i < entries.length; i++) {
      entries[i].$1.classList.toggle('is-active', i == activeIndex);
    }
  }

  web.EventStreamProviders.scrollEvent
      .forTarget(web.window)
      .listen((_) => update());
  update();
}

void _wireNavDropdowns() {
  final dropdowns = web.document.querySelectorAll('.docs-nav-dropdown');
  if (dropdowns.length == 0) return;

  web.EventStreamProviders.clickEvent.forTarget(web.document).listen((
    web.MouseEvent event,
  ) {
    final target = event.target as web.Node?;
    for (var i = 0; i < dropdowns.length; i++) {
      final el = dropdowns.item(i) as web.HTMLDetailsElement?;
      if (el != null && el.open && (target == null || !el.contains(target))) {
        el.open = false;
      }
    }
  });
}
