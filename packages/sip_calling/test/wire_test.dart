import 'dart:convert';

import 'package:crypto/crypto.dart' show md5, sha256;
import 'package:sip_calling/src/account.dart';
import 'package:sip_calling/src/digest.dart';
import 'package:sip_calling/src/model.dart';
import 'package:sip_calling/src/wire.dart';
import 'package:test/test.dart';

SipAccount account({
  String endpoint = 'wss://edge.example.test/sip',
  String uri = 'sip:0004@reg.example.test:5060',
  String? realm,
}) => SipAccount(
  webSocketUrl: endpoint,
  addressOfRecord: uri,
  password: 'not-a-secret',
  realm: realm,
);

Packet challenge(String value, {int code = 401}) => Packet(
  'SIP/2.0 $code Challenge',
  [(code == 401 ? 'WWW-Authenticate' : 'Proxy-Authenticate', value)],
);

void main() {
  test('endpoint, domain and user are independent', () {
    final a = account();
    expect(a.registrar, 'sip:reg.example.test:5060');
    expect(a.user, '0004');
    expect(a.target('*1#'), 'sip:*1%23@reg.example.test:5060');
    expect(a.target('+15550000000'), 'sip:+15550000000@reg.example.test:5060');
    expect(account(uri: 'sip:007@[::1]:5061').authority, '[::1]:5061');
    expect(a.toString(), isNot(contains(a.password)));
    for (final value in [
      '',
      '770 @abc',
      '999\r\nInjected: true',
      'https://example.test/',
      '1,2',
    ]) {
      expect(() => a.target(value), throwsArgumentError);
    }
    for (final value in [
      'ws://remote.invalid',
      'wss://me:password@test.invalid',
      'https://x.invalid',
      'wss://x.invalid/?token=t',
      'wss://x.invalid:0/',
    ]) {
      expect(() => account(endpoint: value), throwsArgumentError);
    }
    for (final value in [
      'sip:user@example.test:0',
      'sip:user@[:::]',
      'sip:a@-a',
      'sip:100',
      'sip:help@server.invalid\nVia: fake',
      'sip:100@domain:65536',
    ]) {
      expect(() => account(uri: value), throwsArgumentError);
    }
  });

  test('compact fields, repeated routes, folded lines and UTF-8 length', () {
    final p = Packet('INVITE sip:01@example.test SIP/2.0', [
      ('v', 'SIP/2.0/WSS from.invalid;branch=z9hG4bK-ab'),
      ('f', '"Example, Test" <sip:0004@test.invalid>;tag=one'),
      ('t', '<sip:01@example.test>'),
      ('i', 'call'),
      ('CSeq', '1 INVITE'),
      ('Record-Route', '<sip:p1;lr>'),
      ('Record-Route', '<sip:p2;lr>'),
    ], 'А').encode();
    expect(p, endsWith('Content-Length: 2\r\n\r\nА'));
    final parsed = Packet.parse(p.replaceFirst('CSeq: 1', 'CSeq:\r\n 1'));
    expect(parsed.branch, 'z9hG4bK-ab');
    expect(parsed.id, 'call');
    expect(parsed.fromTag, 'one');
    expect(parsed.toTag, isNull);
    expect(parsed.uri, 'sip:01@example.test');
    expect(parsed.method, 'INVITE');
    expect(userPart(parsed.require('From')), '0004');
    expect(parsed.reply(200, localTag: 'answer').toTag, 'answer');
    expect(parsed.reply(200).all('Record-Route'), [
      '<sip:p1;lr>',
      '<sip:p2;lr>',
    ]);
    for (final bad in [
      p.replaceFirst('2\r\n\r\nА', '1\r\n\r\nА'),
      'bad packet',
      p.replaceFirst('i: call', 'i: call\r\nCall-ID: other'),
      p.replaceFirst('1 INVITE', '1 BYE'),
      p.replaceFirst('Content-Length:', 'l: 2\r\nContent-Length:'),
    ]) {
      expect(() => Packet.parse(bad), throwsA(isA<SipFailure>()));
    }
    expect(
      () => Packet('SIP/2.0 200 OK', [('From', 'a\r\nb')]).encode(),
      throwsA(isA<SipFailure>()),
    );
    expect(splitList('"A, B" <sip:p1;lr>, <sip:p2;lr>').toList(), [
      '"A, B" <sip:p1;lr>',
      '<sip:p2;lr>',
    ]);
  });

  test(
    'legacy 401 with no qop uses registrar URI and requested realm',
    () async {
      final a = account();
      final digest = Digest(a);
      final header = await digest.authorize(
        challenge('Digest realm="voice", nonce="sample"'),
        'REGISTER',
        a.registrar,
      );
      expect(header.$1, 'Authorization');
      String h(String s) => md5.convert(utf8.encode(s)).toString();
      final a1 = h('0004:voice:not-a-secret');
      final a2 = h('REGISTER:sip:reg.example.test:5060');
      expect(header.$2, contains('response="${h('$a1:sample:$a2')}"'));
      expect(header.$2, isNot(contains('qop=')));
      expect(header.$2, isNot(contains(a.password)));
    },
  );

  test(
    'proxy challenge chooses SHA-256, handles escaped opaque and nonce count',
    () async {
      final a = account();
      final digest = Digest(a);
      final q = challenge('Digest realm="voice", nonce="a"', code: 407);
      q.headers.add((
        'Proxy-Authenticate',
        r'Digest realm="voice", nonce="b", algorithm=SHA-256, qop="auth,auth-int", opaque="a,\"b"',
      ));
      final (name, value) = await digest.authorize(
        q,
        'INVITE',
        a.target('002'),
      );
      expect(name, 'Proxy-Authorization');
      expect(value, contains('algorithm=SHA-256'));
      expect(value, contains('nc=00000001'));
      expect(value, contains(r'opaque="a,\"b"'));
      final cnonce = RegExp('cnonce="([a-f0-9]+)"').firstMatch(value)![1]!;
      String h(String s) => sha256.convert(utf8.encode(s)).toString();
      final a1 = h('0004:voice:not-a-secret');
      final a2 = h('INVITE:sip:002@reg.example.test:5060');
      expect(
        value,
        contains('response="${h('$a1:b:00000001:$cnonce:auth:$a2')}"'),
      );
      expect(
        (await digest.authorize(q, 'BYE', a.target('004'))).$2,
        contains('nc=00000002'),
      );
    },
  );

  test(
    'malformed challenges, unexpected realms and unsupported qop fail closed',
    () async {
      final a = account(realm: 'voice');
      for (final value in [
        'Basic realm="voice"',
        'Digest realm="voice"',
        'Digest realm="other",nonce="private"',
        'Digest realm="voice",nonce="a",qop="auth-int"',
        'Digest realm="voice",nonce="a",algorithm=Unknown',
        'Digest realm="voice",realm="duplicate",nonce="a"',
      ]) {
        await expectLater(
          Digest(a).authorize(challenge(value), 'REGISTER', a.registrar),
          throwsA(
            isA<SipFailure>().having(
              (e) => e.kind,
              'kind',
              SipError.authentication,
            ),
          ),
        );
      }
    },
  );
}
