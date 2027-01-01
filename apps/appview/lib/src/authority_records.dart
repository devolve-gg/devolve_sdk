import 'dart:convert';

import 'package:devolve_publishing/authority_records.dart';
import 'package:devolve_worlds/devolve_worlds.dart' show isWorldRkey;
import 'package:http/http.dart' as http;

import 'game_authority_accounts.dart';

final _worldHostDid = RegExp(r'^did:[a-z]+:[A-Za-z0-9.:%_-]+$');

bool isAuthorityWorldKey(Object? value) {
  if (value is! String || value.length > 1025) return false;
  final parts = value.split('/');
  return parts.length == 2 &&
      parts[0].length <= 512 &&
      _worldHostDid.hasMatch(parts[0]) &&
      isWorldRkey(parts[1]);
}

/// The caller supplies record content. Only the service chooses the target
/// DID, PDS and access token. Raw account sessions never cross this endpoint.
class AuthorityRecordWriter {
  AuthorityRecordWriter(this.accounts, this.pds, this.client);
  final GameAuthorityAccounts accounts;
  final Uri pds;
  final http.Client client;
  final _sessions = <String, ({AuthoritySession session, DateTime expires})>{};

  final _issuing = <String, Future<AuthoritySession>>{};

  Future<AuthoritySession> _session(
    String scope,
    bool Function() allowIssue,
  ) async {
    final cached = _sessions[scope];
    if (cached != null && DateTime.now().isBefore(cached.expires)) {
      return cached.session;
    }
    Future<AuthoritySession> issue() async {
      if (!allowIssue()) {
        throw const GameAuthorityException(429, 'rate_limited');
      }
      final session = await accounts.issueWorkerSession(scope);
      if (_sessions.length >= 1024) _sessions.remove(_sessions.keys.first);
      _sessions[scope] = (
        session: session,
        expires: DateTime.now().add(const Duration(minutes: 9)),
      );
      return session;
    }

    return _issuing.putIfAbsent(
      scope,
      () => issue().whenComplete(() {
        _issuing.remove(scope);
      }),
    );
  }

  Future<void> commit(
    String scope,
    Object? world,
    Object? raw, {
    required bool Function() allowIssue,
  }) async {
    if (world is! String ||
        !isAuthorityWorldKey(world) ||
        raw is! List ||
        raw.isEmpty ||
        raw.length > 8) {
      throw const GameAuthorityException(400, 'invalid_records');
    }
    final writes = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is! Map) {
        throw const GameAuthorityException(400, 'invalid_records');
      }
      final collection = item['collection'];
      final key = item['rkey'];
      final value = item['value'];
      if (!approvedCollection(collection) ||
          key is! String ||
          !RegExp(r'^[A-Za-z0-9._:~-]{1,128}$').hasMatch(key) ||
          value is! Map ||
          value[r'$type'] != collection ||
          value['world'] != world ||
          utf8.encode(jsonEncode(value)).length > 16384) {
        throw const GameAuthorityException(400, 'invalid_records');
      }
      writes.add({'collection': collection, 'rkey': key, 'value': value});
    }
    // Only an admitted world's existing binding may be used for a write.
    if (await accounts.lookup(scope) == null) {
      throw const GameAuthorityException(404, 'not_provisioned');
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final session = await _session(scope, allowIssue);
      final single = writes.length == 1;
      final request =
          http.Request(
              'POST',
              pds.resolve(
                single
                    ? '/xrpc/com.atproto.repo.putRecord'
                    : '/xrpc/com.atproto.repo.applyWrites',
              ),
            )
            ..followRedirects = false
            ..headers.addAll({
              'Authorization': 'Bearer ${session.accessJwt}',
              'Content-Type': 'application/json',
            })
            ..body = jsonEncode({
              'repo': session.did,
              if (single) ...{
                'collection': writes.first['collection'],
                'rkey': writes.first['rkey'],
                'record': writes.first['value'],
              } else
                'writes': [
                  for (final w in writes)
                    {r'$type': 'com.atproto.repo.applyWrites#update', ...w},
                ],
            });
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 10));
      await response.stream.drain<void>().timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) return;
      if (response.statusCode != 401) break;
      if (_sessions[scope]?.session == session) _sessions.remove(scope);
    }
    throw const GameAuthorityException(502, 'pds_write_failed');
  }
}
