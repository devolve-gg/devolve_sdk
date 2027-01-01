import 'dart:io';
import 'dart:math';

import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

Future<Json> manageWorkerSecret({
  required http.Client client,
  required Uri host,
  required String publisher,
  required String game,
  required String action,
  required String? name,
  String? dailyLimit,
  required Future<Json?> Function(String, String, String) read,
  required Future<void> Function(Uri) open,
}) async {
  final payload = <String, dynamic>{
    'publisher': publisher,
    'game': game,
    'action': action,
  };
  if (name != null) {
    if (!validWorkerSecretName(name))
      throw const PublishingException('Invalid secret name.');
    payload['name'] = name;
  }
  if (action == 'set') {
    final limit = dailyLimit == null
        ? defaultWorkerSecretDailyLimit
        : int.tryParse(dailyLimit, radix: 10);
    if (limit == null || limit < 1 || limit > maxWorkerSecretDailyLimit) {
      throw const PublishingException(
        'Use --daily-limit with a number from 1 to $maxWorkerSecretDailyLimit.',
      );
    }
    payload['dailyLimit'] = limit;
    final rules = secretGrants(
      await publishedWorkerHttpGrants(publisher, game, read),
      name!,
    );
    if (rules.isEmpty)
      throw const PublishingException(
        'The published room worker has no destination for this secret.',
      );
    stderr.writeln('Allow $name for $publisher, game $game on ${host.origin}');
    stderr.writeln(
      'Each service receives the key. Only approve trusted services. '
      'Use a restricted key with a provider spending cap.',
    );
    stderr.writeln(
      'Maximum $limit calls per UTC day across these destinations.',
    );
    stderr.writeln(
      "Allowed callers: ${rules.first['world']['callers'].join(', ')}",
    );
    for (final rule in rules) {
      final auth = rule['auth'];
      stderr.writeln(
        "  ${rule['module']}  ${rule['moduleCid']}\n  ${rule['method']} ${rule['url']}  (${auth['header']}, ${auth['scheme'] ?? 'raw value'})",
      );
      final path = rule['responsePath'];
      stderr.writeln(
        path == null
            ? '  The worker receives the HTTP status only.'
            : '  The worker can read and share the JSON value at $path.',
      );
    }
    if (!stdin.hasTerminal)
      throw const PublishingException(
        'Use an interactive terminal to approve destinations and enter the secret.',
      );
    stderr.write('Approve these destinations? [y/N] ');
    if (stdin.readLineSync()?.trim().toLowerCase() != 'y')
      throw const PublishingException('Cancelled.');
    stderr.write('Secret value: ');
    final echo = stdin.echoMode;
    try {
      stdin.echoMode = false;
      payload['value'] = stdin.readLineSync();
    } finally {
      stdin.echoMode = echo;
      stderr.writeln();
    }
    payload['approval'] = hashJson(rules);
  }

  final random = Random.secure();
  final verifier = List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  String? flow;
  final callback = await OAuthLoopback.open(
    applicationName: 'Devolve Publisher CLI',
    accept: (uri) async =>
        flow != null &&
        uri.queryParameters['state'] == flow &&
        uri.queryParameters['iss'] == host.origin,
  );
  try {
    final start = await readJson(
      client,
      host
          .resolve('/auth/publisher-secret/start')
          .replace(
            queryParameters: {
              'handle': publisher,
              'handoff': hashSecret(verifier),
              'port': callback.redirectUri.port.toString(),
              'format': 'json',
            },
          ),
    );
    final id = start?['flow'];
    if (id is! String || !RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(id))
      throw const PublishingException('Invalid publisher authorization.');
    flow = id;
    final browser = host
        .resolve('/auth/continue')
        .replace(queryParameters: {'flow': id});
    if (start?['authorizationUrl'] != browser.toString())
      throw const PublishingException('Unexpected authorization URL.');
    await open(browser);
    final redirect = await callback.callback.timeout(
      const Duration(minutes: 5),
    );
    final code = redirect.queryParameters['code'];
    if (code == null || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(code))
      throw const PublishingException('Publisher authorization failed.');
    return (await readJson(
      client,
      host.resolve('/publisher/secret').replace(queryParameters: {'flow': id}),
      method: 'POST',
      headers: {
        'authorization': 'Bearer $verifier',
        'X-Devolve-Publisher-Code': code,
      },
      body: payload,
    ))!;
  } finally {
    await callback.close();
  }
}
