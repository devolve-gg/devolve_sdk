import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

void main() {
  final rule = {
    'module': 'chat.wasm',
    'method': 'POST',
    'url': 'https://api.example.com/v1/messages?format=json',
  };
  final worker = {
    'module': 'chat.wasm',
    'abi': 2,
    'http': [rule],
    'operations': <String, dynamic>{},
    'world': {
      'capacity': 2,
      'tickHz': 20,
      'callers': ['player'],
    },
  };
  test('credentialed response selection permits a single bounded path', () {
    final auth = {'header': 'X-API-Key', 'secret': 'key'};
    final selected = {
      ...rule,
      'auth': auth,
      'responsePath': '/translations/0/text',
    };
    expect(workerHttpRule(selected)['responsePath'], '/translations/0/text');
    expect(
      () => workerHttpRule({...rule, 'responsePath': '/text'}),
      throwsFormatException,
    );
    for (final path in [
      null,
      '',
      '/',
      '/a//b',
      '/a/*',
      '/..',
      '/a\n',
      '/a' * 9,
      '/${'a' * 256}',
    ]) {
      expect(
        () => workerHttpRule({...selected, 'responsePath': path}),
        throwsFormatException,
      );
    }
  });

  test('room HTTP is opt-in and only declared modules get grants', () {
    expect(workerDescriptor(worker)['http'], [rule]);
    for (final changes in [
      {'abi': 1},
      {
        'http': [rule, rule],
      },
      {
        'http': [
          {...rule, 'module': 'undeclared.wasm'},
        ],
      },
      {
        'http': [
          {...rule, 'method': 'DELETE'},
        ],
      },
      {
        'http': [
          {
            ...rule,
            'auth': {'secret': 'key', 'header': 'host'},
          },
        ],
      },
      {
        'http': [
          {
            ...rule,
            'auth': {
              'secret': 'key',
              'header': 'x-api-key',
              'scheme': 'bad\nvalue',
            },
          },
        ],
      },
    ]) {
      expect(
        () => workerDescriptor({...worker, ...changes}),
        throwsFormatException,
      );
    }
    for (final url in [
      'http://example.com/',
      'https://*.example.com/',
      'https://example.com/*',
      'https://127.0.0.1/',
      'https://user@example.com/',
      'https://example.com:8000/',
      'https://example.com/a#frag',
      'https://example.com/a/../b',
    ]) {
      expect(
        () => workerHttpRule({...rule, 'url': url}),
        throwsFormatException,
        reason: url,
      );
    }
  });
}
