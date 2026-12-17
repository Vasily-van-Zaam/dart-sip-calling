import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'account.dart';
import 'model.dart';
import 'wire.dart';

/// RFC 3261 / RFC 8760. Challenge state is scoped to the current connection.
/// Never forwards authentication to an alternate endpoint or URI.
final class Digest {
  Digest(this.account);
  final SipAccount account;
  final _counts = <(bool, String, String), int>{};

  Map<String, String> _select(Packet challenge) {
    final proxy = challenge.code == 407;
    final options = challenge.all(
      proxy ? 'Proxy-Authenticate' : 'WWW-Authenticate',
    );
    final candidates = <Map<String, String>>[];
    var seenRealm = false, matchedRealm = false;
    for (final option in options) {
      final values = _parse(option);
      if (values == null ||
          values['realm']?.isNotEmpty != true ||
          values['nonce']?.isNotEmpty != true) {
        continue;
      }
      seenRealm = true;
      if (account.realm != null && values['realm'] != account.realm) continue;
      matchedRealm = true;
      final algorithm = (values['algorithm'] ?? 'MD5').toUpperCase();
      if (algorithm != 'MD5' && algorithm != 'SHA-256') continue;
      final qop = values['qop'];
      if (qop != null &&
          !qop
              .toLowerCase()
              .split(',')
              .map((item) => item.trim())
              .contains('auth')) {
        continue;
      }
      if (values['userhash']?.toLowerCase() == 'true') continue;
      candidates.add(values);
      if (algorithm == 'SHA-256') break;
    }
    if (candidates.isEmpty) {
      final issue = options.isEmpty
          ? AuthenticationIssue.missingChallenge
          : seenRealm && !matchedRealm
          ? AuthenticationIssue.realmMismatch
          : AuthenticationIssue.unsupportedChallenge;
      throw SipFailure(
        SipError.authentication,
        status: challenge.code,
        authenticationIssue: issue,
      );
    }
    return candidates.last;
  }

  bool isFreshStale(Packet previous, Packet next) {
    final old = _select(previous);
    final current = _select(next);
    return current['stale']?.toLowerCase() == 'true' &&
        current['realm'] == old['realm'] &&
        current['nonce'] != old['nonce'];
  }

  Future<Header> authorize(Packet challenge, String method, String uri) async {
    final proxy = challenge.code == 407;
    final params = _select(challenge);
    final algorithm = (params['algorithm'] ?? 'MD5').toUpperCase();
    final digest = algorithm == 'SHA-256' ? sha256 : md5;
    String hash(String input) => digest.convert(utf8.encode(input)).toString();
    final user = account.authorizationUser;
    final realm = params['realm']!;
    final nonce = params['nonce']!;

    final fields = [
      'username=${_quote(user)}',
      'realm=${_quote(realm)}',
      'nonce=${_quote(nonce)}',
      'uri=${_quote(uri)}',
      'algorithm=$algorithm',
      if (params['opaque'] case final opaque?) 'opaque=${_quote(opaque)}',
    ];
    var nc = '', cnonce = '';
    if (params.containsKey('qop')) {
      final key = (proxy, realm, nonce);
      if (_counts.length >= 16 && !_counts.containsKey(key)) {
        _counts.remove(_counts.keys.first);
      }
      final count = _counts.update(key, (n) => n + 1, ifAbsent: () => 1);
      nc = count.toRadixString(16).padLeft(8, '0');
      cnonce = token();
      fields.addAll(['qop=auth', 'nc=$nc', 'cnonce="$cnonce"']);
    }
    final String response;
    if (account.signDigest case final signer?) {
      try {
        response = await signer(
          SipDigestRequest(
            method: method,
            uri: uri,
            realm: realm,
            algorithm: algorithm,
            nonce: nonce,
            qop: nc.isEmpty ? '' : 'auth',
            nonceCount: nc,
            clientNonce: cnonce,
          ),
        );
      } catch (_) {
        // Never leak provider or delegated API error bodies.
        throw SipFailure(SipError.authentication, status: challenge.code);
      }
      if (response.length != (algorithm == 'SHA-256' ? 64 : 32) ||
          !RegExp(r'^[a-fA-F0-9]+$').hasMatch(response)) {
        throw SipFailure(SipError.authentication, status: challenge.code);
      }
    } else {
      final a1 = hash('$user:$realm:${account.password}');
      final a2 = hash('$method:$uri');
      response = nc.isEmpty
          ? hash('$a1:$nonce:$a2')
          : hash('$a1:$nonce:$nc:$cnonce:auth:$a2');
    }
    fields.add('response="$response"');
    return (
      proxy ? 'Proxy-Authorization' : 'Authorization',
      'Digest ${fields.join(', ')}',
    );
  }
}

String _quote(String value) =>
    '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';

Map<String, String>? _parse(String text) {
  final prefix = RegExp(r'^Digest\s+', caseSensitive: false).firstMatch(text);
  if (prefix == null) return null;
  final parts = <String, String>{};
  for (final pair in splitList(text.substring(prefix.end))) {
    final separator = pair.indexOf('=');
    if (separator < 1) return null;
    final name = pair.substring(0, separator).trim().toLowerCase();
    var value = pair.substring(separator + 1).trim();
    if (value.startsWith('"')) {
      if (value.length < 2 || !value.endsWith('"')) return null;
      value = value
          .substring(1, value.length - 1)
          .replaceAllMapped(RegExp(r'\\(.)'), (match) => match[1]!);
    }
    if (parts.containsKey(name)) return null;
    parts[name] = value;
  }
  return parts;
}
