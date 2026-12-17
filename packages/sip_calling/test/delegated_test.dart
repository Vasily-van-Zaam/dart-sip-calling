import 'dart:async';
import 'package:sip_calling/sip_calling.dart';
import 'package:test/test.dart';
import 'lab.dart';

SipAccount delegated(
  Future<String> Function(SipDigestRequest) sign, {
  String? realm = 'voice.example.test',
  String password = '',
}) => SipAccount(
  webSocketUrl: 'wss://edge.example.test',
  addressOfRecord: 'sip:007@$testDomain',
  realm: realm,
  password: password,
  signDigest: sign,
);

void main() {
  test(
    'a revoked account cannot request another digest after a two-hop challenge',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      final waiting = Completer<String>();
      int signatures = 0;
      lab.onRegister = (p) {
        if (p.require('Expires') == '0') {
          lab.reply(p, 200);
          return;
        }
        if (p.first('Proxy-Authorization') == null) {
          lab.reply(
            p,
            407,
            extra: const [('Proxy-Authenticate', authChallenge)],
          );
        } else {
          lab.reply(p, 401, extra: const [('WWW-Authenticate', authChallenge)]);
        }
      };
      final start = expectLater(
        lab.client.register(
          delegated((_) async {
            signatures++;
            if (signatures == 2) return waiting.future;
            return 'a' * 32;
          }),
        ),
        throwsA(isA<SipFailure>()),
      );
      await settle();
      expect(signatures, 2);
      await lab.client.unregister();
      waiting.complete('b' * 32);
      await start;
      expect(signatures, 2);
    },
  );
  test('cancel while signing releases the call immediately', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    final gate = Completer<String>();
    await lab.client.register(delegated((_) => gate.future));
    final id = lab.client.dial('202');
    await settle();
    lab.reply(
      lab.sent.last,
      407,
      extra: const [('Proxy-Authenticate', authChallenge)],
    );
    await settle();
    await lab.client.hangUp(id);
    await settle();
    final stillActive = lab.client.calls.isNotEmpty;
    gate.complete('c' * 32);
    await settle();
    expect(stillActive, isFalse);
    expect(
      lab.events.whereType<CallInfo>().last.endReason,
      EndReason.cancelled,
    );
    expect(lab.sent.where((p) => p.method == 'INVITE'), hasLength(1));
  });
  test('CSeq follows wire order when signing completes out of order', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    final gate = Completer<String>();
    int n = 0;
    await lab.client.register(
      delegated((_) async => ++n == 1 ? gate.future : 'f' * 32),
    );
    final id = await lab.dial();
    lab.onPacket = (p) {
      if (p.method != 'INFO') return;
      if (p.first('Proxy-Authorization') == null) {
        lab.reply(p, 407, extra: const [('Proxy-Authenticate', authChallenge)]);
      } else {
        lab.reply(p, 200);
      }
    };
    final one = lab.client.sendDtmf(id, '1');
    await settle();
    final two = lab.client.sendDtmf(id, '2');
    await settle();
    gate.complete('f' * 32);
    await Future.wait([one, two]);
    expect(lab.sent.where((p) => p.method == 'INFO').map((p) => p.seq), [
      2,
      3,
      4,
      5,
    ]);
  });
  test('delegated and local secrets cannot overlap or omit the realm', () {
    Future<String> sign(SipDigestRequest _) async => '0' * 32;
    expect(() => delegated(sign, realm: null), throwsArgumentError);
    expect(() => delegated(sign, password: 'unused'), throwsArgumentError);
    expect(delegated(sign).password, isEmpty);
  });
  test(
    'delegated registration and INVITE use different methods, targets and algorithms',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      final requests = <SipDigestRequest>[];
      final profile = delegated((challenge) async {
        requests.add(challenge);
        expect(challenge.toString(), isNot(contains(challenge.nonce)));
        return 'a' * (challenge.algorithm == 'MD5' ? 32 : 64);
      });
      lab.onRegister = (p) {
        if (p.first('Authorization') == null) {
          lab.reply(p, 401, extra: const [('WWW-Authenticate', authChallenge)]);
        } else {
          lab.reply(p, 200);
        }
      };
      await lab.client.register(profile);
      expect(requests.single.method, 'REGISTER');
      expect(requests.single.uri, profile.registrar);
      expect(requests.single.nonceCount, isEmpty);
      expect(
        lab.sent.last.require('Authorization'),
        contains('response="${'a' * 32}"'),
      );
      lab.client.dial('002');
      await settle();
      lab.reply(
        lab.sent.last,
        407,
        extra: const [
          (
            'Proxy-Authenticate',
            '$authChallenge, algorithm=SHA-256, qop="auth"',
          ),
        ],
      );
      await settle();
      expect(requests.last.method, 'INVITE');
      expect(requests.last.uri, profile.target('002'));
      expect(requests.last.qop, 'auth');
      expect(requests.last.nonceCount, '00000001');
      expect(requests.last.clientNonce, isNotEmpty);
      expect(
        lab.sent.last.require('Proxy-Authorization'),
        contains('response="${'a' * 64}"'),
      );
      lab.reply(lab.sent.last, 486);
      await settle();
    },
  );
  test(
    'reject sign errors, injected headers and bad lengths before sending',
    () async {
      for (final value in ['error', 'aa', 'g' * 32, 'a' * 30 + '\r\n']) {
        final lab = Lab();
        addTearDown(lab.dispose);
        lab.onRegister = (p) => lab.reply(
          p,
          401,
          extra: const [('WWW-Authenticate', authChallenge)],
        );
        await expectLater(
          lab.client.register(
            delegated((_) async {
              if (value == 'error') throw Exception('private');
              return value;
            }),
          ),
          throwsA(
            isA<SipFailure>().having(
              (e) => e.kind,
              'kind',
              SipError.authentication,
            ),
          ),
        );
        expect(lab.sent, hasLength(1));
      }
    },
  );
  test('late signing result cannot publish after logout', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    final gate = Completer<String>();
    lab.onRegister = (p) {
      if (p.require('Expires') == '0') {
        lab.reply(p, 200);
      } else {
        lab.reply(p, 401, extra: const [('WWW-Authenticate', authChallenge)]);
      }
    };
    final start = expectLater(
      lab.client.register(delegated((_) => gate.future)),
      throwsA(isA<SipFailure>()),
    );
    await settle();
    await lab.client.unregister();
    gate.complete('a' * 32);
    await start;
    expect(lab.sent.every((p) => p.first('Authorization') == null), isTrue);
  });
}
