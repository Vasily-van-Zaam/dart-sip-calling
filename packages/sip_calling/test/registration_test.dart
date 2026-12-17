import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:sip_calling/sip_calling.dart';
import 'package:test/test.dart';

import 'lab.dart';

Matcher failing(SipError kind) =>
    throwsA(isA<SipFailure>().having((e) => e.kind, 'error', kind));

void main() {
  test('missing challenge is different from rejected credentials', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    lab.onRegister = (request) => lab.reply(request, 401);
    await expectLater(lab.register(), failing(SipError.authentication));
    expect(
      lab.client.registration.failure?.authenticationIssue,
      AuthenticationIssue.missingChallenge,
    );
    expect(lab.sent.length, 1);
  });
  test(
    'registration stays up without provider-specific commands, stop releases only own contact',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      lab.onRegister = (request) {
        if (request.first('Authorization') == null) {
          lab.reply(
            request,
            401,
            extra: const [('WWW-Authenticate', authChallenge)],
          );
        } else {
          lab.reply(
            request,
            200,
            extra: [('Contact', request.require('Contact'))],
          );
        }
      };
      await lab.register();
      await settle();
      expect(lab.endpoint, Uri.parse('wss://edge.example.test/'));
      expect(lab.client.registration.phase, RegistrationPhase.registered);
      expect(lab.sent.map((p) => p.method), ['REGISTER', 'REGISTER']);
      final first = lab.sent.first, second = lab.sent.last;
      expect(first.require('Via'), startsWith('SIP/2.0/WSS '));
      expect(second.uri, 'sip:reg.example.test:5060');
      expect(first.id, second.id);
      expect(first.seq + 1, second.seq);
      expect(first.branch, isNot(second.branch));
      expect(
        second.require('Authorization'),
        contains('realm="voice.example.test"'),
      );
      for (final p in lab.sent) {
        expect(p.first('X-Force'), isNull);
        expect(p.encode(), isNot(contains('fake-password')));
      }
      expect(lab.phones, isEmpty);
      await expectLater(lab.register(), failing(SipError.invalidState));
      await lab.client.unregister();
      expect(lab.sent.map((p) => p.seq), [1, 2, 3, 4]);
      expect(lab.sent.last.require('Contact'), isNot('*'));
      expect(lab.sent.last.require('Expires'), '0');
      expect(lab.closed, isTrue);
      expect(lab.client.registration.phase, RegistrationPhase.idle);
      await lab.dispose();
      await lab.dispose();
      await expectLater(lab.register(), failing(SipError.disposed));
    },
  );

  test(
    'wrong realm prevents credential retry; rejected password stops on second challenge',
    () async {
      for (final realm in ['reg.example.test', 'voice.example.test', null]) {
        final lab = Lab();
        lab.onRegister = (p) => lab.reply(
          p,
          401,
          extra: const [('WWW-Authenticate', authChallenge)],
        );
        await expectLater(
          lab.client.register(account(realm: realm)),
          failing(SipError.authentication),
        );
        expect(lab.sent, hasLength(realm == 'reg.example.test' ? 1 : 2));
        expect(lab.client.registration.failure?.status, 401);
        expect(
          lab.client.registration.failure?.authenticationIssue,
          realm == 'reg.example.test'
              ? AuthenticationIssue.realmMismatch
              : AuthenticationIssue.rejectedResponse,
        );
        expect(lab.client.registration.phase, RegistrationPhase.failed);
        expect(lab.closed, isTrue);
        await lab.dispose();
      }
    },
  );

  test('server rejection and errors expose only a reason and code', () async {
    final lab = Lab();
    lab.onRegister = (p) => lab.reply(p, 403);
    await expectLater(lab.register(), failing(SipError.rejected));
    expect(lab.client.registration.failure?.status, 403);
    expect(lab.sent, hasLength(1));
    await lab.dispose();
    final client = CallingClient(
      audio: lab.makePhone,
      connector: (_) => throw StateError('sensitive'),
    );
    await expectLater(client.register(account()), failing(SipError.transport));
    expect(
      client.registration.failure.toString(),
      isNot(contains('sensitive')),
    );
    await client.dispose();
  });

  test(
    'unregister during connection closes late socket and suppresses late results',
    () async {
      final lab = Lab();
      final late = Completer<SipTransport>();
      final client = CallingClient(
        audio: lab.makePhone,
        connector: (_) => late.future,
      );
      final check = expectLater(
        client.register(account()),
        failing(SipError.stopped),
      );
      await client.unregister();
      await check;
      late.complete(lab);
      await settle();
      expect(lab.closed, isTrue);
      expect(lab.sent, isEmpty);
      expect(client.registration.phase, RegistrationPhase.idle);
      await client.dispose();
      await lab.dispose();
    },
  );

  test('renew on granted expiry, no planned refresh after logout', () {
    fakeAsync((clock) {
      final lab = Lab();
      lab.onRegister = (request) {
        if (lab.sent.length == 1) {
          lab.reply(request, 423, extra: const [('Min-Expires', '90')]);
        } else {
          lab.reply(
            request,
            200,
            extra: [
              ('Expires', '100'),
              ('Contact', '<sip:other@other.invalid>;expires=600'),
              (
                'Contact',
                request
                    .require('Contact')
                    .replaceFirst('expires=90', 'expires=10'),
              ),
            ],
          );
        }
      };
      unawaited(lab.register());
      clock.flushMicrotasks();
      expect(lab.client.registration.expires, 10);
      expect(lab.sent.last.require('Expires'), '90');
      clock.elapse(const Duration(seconds: 7));
      expect(lab.sent.length, 2);
      clock.elapse(const Duration(seconds: 1));
      expect(lab.sent.length, 3);
      unawaited(lab.dispose());
      clock.elapse(const Duration(minutes: 1));
      expect(lab.sent.length, 4);
      expect(lab.client.registration.phase, RegistrationPhase.disposed);
      expect(clock.nonPeriodicTimerCount + clock.periodicTimerCount, 0);
    });
  });

  test(
    'connection loss restores a confirmed line; stopping cancels recovery',
    () {
      fakeAsync((clock) {
        final lab = Lab(), replacement = Lab();
        final queue = [lab, replacement];
        final client = CallingClient(
          audio: lab.makePhone,
          connector: (_) async => queue.removeAt(0),
        );
        unawaited(client.register(account()));
        clock.flushMicrotasks();
        expect(client.registration.isRegistered, isTrue);
        unawaited(lab.close());
        clock.flushMicrotasks();
        expect(client.registration.phase, RegistrationPhase.reconnecting);
        clock.elapse(const Duration(seconds: 1));
        expect(client.registration.isRegistered, isTrue);
        expect(replacement.sent.single.method, 'REGISTER');
        unawaited(replacement.close());
        clock.flushMicrotasks();
        unawaited(client.dispose());
        clock.elapse(const Duration(seconds: 30));
        expect(client.registration.phase, RegistrationPhase.disposed);
        expect(clock.nonPeriodicTimerCount + clock.periodicTimerCount, 0);
      });
    },
  );

  test(
    'unmatched transaction and malformed frames cannot complete REGISTER',
    () async {
      final lab = Lab(autoRegister: false);
      final done = lab.register();
      await settle();
      final request = lab.sent.single;
      lab.received.add('invalid');
      lab.received.add(
        request.reply(200).encode().replaceAll(request.branch, 'z9hG4bKwrong'),
      );
      lab.received.add(
        request.reply(200).encode().replaceAll(request.fromTag!, 'wrong'),
      );
      await settle();
      expect(lab.client.registration.phase, RegistrationPhase.registering);
      lab.onRegister = (p) => lab.reply(p, 200);
      lab.reply(request, 200);
      await done;
      await lab.dispose();
    },
  );

  test('no response expires the initial transaction and does not retry', () {
    fakeAsync((clock) {
      final lab = Lab(autoRegister: false);
      SipError? error;
      unawaited(
        lab.register().catchError((Object f) {
          error = (f as SipFailure).kind;
        }),
      );
      clock.elapse(const Duration(seconds: 20));
      expect(error, SipError.timeout);
      expect(lab.sent, hasLength(1));
      expect(lab.closed, isTrue);
      unawaited(lab.dispose());
    });
  });
}
