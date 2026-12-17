import 'dart:convert';
import 'dart:math';

import 'model.dart';

typedef Header = (String, String);

final _random = Random.secure();
String token([int bytes = 12]) => List.generate(
  bytes,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

Never malformed() => throw const SipFailure(SipError.protocol);

const _compact = {
  'v': 'via',
  'f': 'from',
  't': 'to',
  'm': 'contact',
  'i': 'call-id',
  'l': 'content-length',
  'c': 'content-type',
  'k': 'supported',
  'o': 'event',
};
String _key(String name) => _compact[name.toLowerCase()] ?? name.toLowerCase();
final _control = RegExp(r'[\x00-\x08\x0a-\x1f\x7f]');
final _name = RegExp(r"^[A-Za-z0-9.!%*_+~'-]+$");
final _request = RegExp(r'^([A-Z]+) ([^ \t]+) SIP/2\.0$');
final _status = RegExp(r'^SIP/2\.0 ([1-6]\d\d)(?: .*)?$');
final _sequence = RegExp(r'^(\d{1,10})[ \t]+([A-Z]+)$');

/// Keep repeated headers in order. Never log the wire representation.
final class Packet {
  Packet(this.start, this.headers, [this.body = '']);

  final String start;
  final List<Header> headers;
  final String body;
  late final int? code = int.tryParse(_status.firstMatch(start)?[1] ?? '');
  late final String method =
      _sequence.firstMatch(require('CSeq'))?[2] ?? malformed();
  late final int seq = int.parse(
    _sequence.firstMatch(require('CSeq'))?[1] ?? malformed(),
  );
  late final String id = require('Call-ID');
  late final String branch = parameter(require('Via'), 'branch') ?? malformed();
  late final String? uri = _request.firstMatch(start)?[2];
  late final String? fromTag = tag(require('From'));
  late final String? toTag = tag(require('To'));

  Iterable<String> all(String name) {
    final key = _key(name);
    return headers.where((h) => _key(h.$1) == key).map((h) => h.$2);
  }

  String? first(String name) => all(name).firstOrNull;
  String require(String name) => first(name) ?? malformed();

  factory Packet.parse(String raw) {
    if (raw.length > 1024 * 1024) malformed();
    final offset = raw.indexOf('\r\n\r\n');
    if (offset < 0 || offset > 65536) malformed();
    final lines = raw
        .substring(0, offset)
        .replaceAll(RegExp(r'\r\n[ \t]+'), ' ')
        .split('\r\n');
    final start = lines.first;
    if (_control.hasMatch(start) || lines.length > 256) malformed();
    final fields = <Header>[];
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon < 1 || _control.hasMatch(line)) malformed();
      final name = line.substring(0, colon).trimRight();
      if (!_name.hasMatch(name)) malformed();
      fields.add((name, line.substring(colon + 1).trim()));
    }
    final result = Packet(start, fields, raw.substring(offset + 4));
    for (final key in ['From', 'To', 'Call-ID', 'CSeq']) {
      if (result.all(key).length != 1 || result.require(key).isEmpty) {
        malformed();
      }
    }
    if (result.all('Content-Length').length > 1) malformed();
    final length = result.first('Content-Length');
    if (length != null &&
        (!RegExp(r'^\d+$').hasMatch(length) ||
            int.tryParse(length) != utf8.encode(result.body).length)) {
      malformed();
    }
    if (result.code == null &&
        _request.firstMatch(start)?[1] != result.method) {
      malformed();
    }
    if (result.seq > 2147483647 || result.branch.isEmpty) malformed();
    fields.removeWhere((h) => _key(h.$1) == 'content-length');
    return result;
  }

  String encode() {
    if (_control.hasMatch(start)) malformed();
    final buffer = StringBuffer('$start\r\n');
    for (final (name, value) in headers) {
      if (!_name.hasMatch(name) ||
          _control.hasMatch(value) ||
          _key(name) == 'content-length') {
        malformed();
      }
      buffer.write('$name: $value\r\n');
    }
    return (buffer
          ..write('Content-Length: ${utf8.encode(body).length}\r\n\r\n$body'))
        .toString();
  }

  Packet reply(
    int status, {
    String? localTag,
    List<Header> extra = const [],
    String body = '',
  }) {
    final to = require('To');
    return Packet('SIP/2.0 $status ${_phrases[status] ?? 'Response'}', [
      for (final v in all('Via')) ('Via', v),
      for (final route in all('Record-Route')) ('Record-Route', route),
      ('From', require('From')),
      ('To', localTag == null || toTag != null ? to : '$to;tag=$localTag'),
      ('Call-ID', id),
      ('CSeq', require('CSeq')),
      ...extra,
    ], body);
  }
}

const _phrases = {
  100: 'Trying',
  180: 'Ringing',
  200: 'OK',
  400: 'Bad Request',
  403: 'Forbidden',
  405: 'Method Not Allowed',
  408: 'Request Timeout',
  415: 'Unsupported Media Type',
  420: 'Bad Extension',
  480: 'Temporarily Unavailable',
  481: 'Call/Transaction Does Not Exist',
  486: 'Busy Here',
  487: 'Request Terminated',
  488: 'Not Acceptable Here',
  489: 'Bad Event',
  491: 'Request Pending',
  500: 'Server Internal Error',
  501: 'Not Implemented',
  503: 'Service Unavailable',
  603: 'Decline',
};

String? parameter(String value, String name) {
  final regex = RegExp(
    '(?:^|;)\\s*$name\\s*=\\s*([^;,\\s>]+)',
    caseSensitive: false,
  );
  return regex.firstMatch(value)?[1];
}

String? tag(String address) =>
    parameter(address.substring(address.lastIndexOf('>') + 1), 'tag');

/// Splits a SIP header list without breaking a quoted display name or URI.
Iterable<String> splitList(String value) sync* {
  var quoted = false, escaped = false, inside = false;
  var start = 0;
  for (var i = 0; i < value.length; i++) {
    final c = value[i];
    if (escaped) {
      escaped = false;
      continue;
    }
    if (quoted && c == r'\') {
      escaped = true;
      continue;
    }
    if (c == '"') {
      quoted = !quoted;
      continue;
    }
    if (quoted) continue;
    if (c == '<') inside = true;
    if (c == '>') inside = false;
    if (c == ',' && !inside) {
      yield value.substring(start, i).trim();
      start = i + 1;
    }
  }
  if (inside || quoted) malformed();
  yield value.substring(start).trim();
}

String addressUri(String address) {
  final match = RegExp(r'<([^<>\s]+)>').firstMatch(address);
  final uri = match?[1] ?? address.split(';').first.trim();
  if (!RegExp(r'^sips?:[^\s<>,"]+$', caseSensitive: false).hasMatch(uri) ||
      _control.hasMatch(uri)) {
    malformed();
  }
  return uri;
}

String userPart(String address) {
  final uri = addressUri(address);
  final stop = uri.indexOf('@');
  if (stop < 0) return '';
  return uri.substring(uri.indexOf(':') + 1, stop).split(':').first;
}
