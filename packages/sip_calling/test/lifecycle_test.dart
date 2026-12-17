import 'dart:async';
import 'package:fake_async/fake_async.dart';
import 'package:sip_calling/sip_calling.dart';
import 'package:test/test.dart';

import 'lab.dart';

void main() {
  test(
    'local mute before capture, media readiness and blocked playback are separate',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      await lab.register();
      final id = lab.client.dial('202', initiallyMuted: true);
      await settle();
      final audio = lab.phones.single;
      expect(audio.muted, isTrue);
      audio.autoConnect = false;
      lab.reply(lab.sent.last, 200, body: answer);
      await settle();
      expect(lab.client.calls.single.phase, CallPhase.connecting);
      audio.signal(AudioSignal.connected);
      audio.signal(AudioSignal.playbackBlocked);
      await settle();
      expect(lab.client.calls.single.phase, CallPhase.active);
      expect(lab.client.calls.single.playbackBlocked, isTrue);
      await lab.client.resumePlayback(id);
      await settle();
      expect(lab.client.calls.single.playbackBlocked, isFalse);
      await lab.client.setMuted(id, false);
      expect(audio.muted, isFalse);
    },
  );

  test('unconnected media is closed instead of leaving SIP active', () {
    fakeAsync((clock) {
      final lab = Lab();
      unawaited(lab.register());
      clock.flushMicrotasks();
      lab.client.dial('002');
      clock.flushMicrotasks();
      lab.phones.single.autoConnect = false;
      lab.reply(lab.sent.last, 200, body: answer);
      clock.elapse(const Duration(seconds: 6));
      expect(lab.sent.last.method, 'BYE');
      expect(lab.client.calls, isEmpty);
      expect(
        lab.events.whereType<CallInfo>().last.endReason,
        EndReason.mediaFailure,
      );
      expect(lab.phones.single.closed, isTrue);
      unawaited(lab.dispose());
      clock.flushMicrotasks();
    });
  });

  test(
    'mute acts locally even while a remote offer is still pending',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      await lab.register();
      final id = await lab.dial();
      final invite = lab.sent[1];
      final gate = Completer<void>();
      lab.phones.single.gate = gate;
      lab.incoming(
        'INVITE',
        id: invite.id,
        tag: invite.fromTag,
        seq: 7,
        body: offer,
      );
      await settle();
      try {
        await lab.client.setMuted(id, true);
        expect(lab.phones.single.muted, isTrue);
      } finally {
        gate.complete();
      }
      await settle();
      expect(lab.client.calls.single.muted, isTrue);
      expect(lab.phones.single.muted, isTrue);
    },
  );
  test(
    'a remote BYE reserves the audio slot until close completes; dispose waits',
    () async {
      final lab = Lab();
      final gate = Completer<void>();
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await lab.dispose();
      });
      await lab.register();
      await lab.dial();
      final invite = lab.sent[1];
      lab.phones.first.closeGate = gate;
      lab.incoming('BYE', id: invite.id, tag: invite.fromTag, seq: 7);
      lab.incoming('INVITE', id: 'second', body: offer);
      await settle();
      await expectLater(
        lab.client.answer(lab.client.calls.last.id),
        throwsA(isA<SipFailure>()),
      );
      expect(lab.phones.length, 1);
      bool done = false;
      final stop = lab.dispose().then((_) {
        done = true;
      });
      await settle();
      expect(done, isFalse);
      gate.complete();
      await stop;
      expect(lab.phones.first.closed, isTrue);
    },
  );

  test(
    'logout releases unconfirmed contact after a delayed authenticated registration',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      lab.onRegister = (p) {
        if (p.seq == 1) {
          lab.reply(p, 401, extra: const [('WWW-Authenticate', authChallenge)]);
        }
        if (p.require('Expires') == '0') lab.reply(p, 200);
      };
      final start = expectLater(lab.register(), throwsA(isA<SipFailure>()));
      await settle();
      expect(lab.sent.length, 2);
      final authed = lab.sent.last;
      final stop = lab.client.unregister();
      lab.reply(authed, 200);
      await stop;
      await start;
      expect(lab.sent.map((p) => p.require('Expires')), ['60', '60', '0']);
      expect(lab.sent.last.id, authed.id);
      expect(lab.client.registration.phase, RegistrationPhase.idle);
    },
  );

  test(
    '401 after 407 regenerates proxy digest; stale nonce is accepted only once',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      lab.onRegister = (p) {
        switch (p.seq) {
          case 1:
            lab.reply(
              p,
              407,
              extra: const [
                ('Proxy-Authenticate', '$authChallenge, qop="auth"'),
              ],
            );
          case 2:
            lab.reply(
              p,
              401,
              extra: const [('WWW-Authenticate', authChallenge)],
            );
          case 3:
            lab.reply(
              p,
              401,
              extra: const [
                (
                  'WWW-Authenticate',
                  'Digest realm="voice.example.test",nonce="next",stale=true',
                ),
              ],
            );
          default:
            lab.reply(p, 200);
        }
      };
      await lab.register();
      expect(lab.sent.length, 4);
      expect(
        lab.sent[1].require('Proxy-Authorization'),
        contains('nc=00000001'),
      );
      expect(
        lab.sent[2].require('Proxy-Authorization'),
        contains('nc=00000002'),
      );
      expect(lab.sent[3].require('Authorization'), contains('nonce="next"'));
    },
  );

  test(
    'ring timeout sends CANCEL and acknowledges an INVITE accepted too late',
    () {
      fakeAsync((clock) {
        final lab = Lab();
        unawaited(lab.register());
        clock.flushMicrotasks();
        lab.client.dial('002');
        clock.flushMicrotasks();
        final invite = lab.sent.last;
        lab.reply(invite, 180);
        clock.elapse(const Duration(seconds: 91));
        expect(lab.sent.last.method, 'CANCEL');
        lab.reply(invite, 200, body: answer);
        clock.flushMicrotasks();
        expect(
          lab.sent
              .skip(2)
              .where((p) => p.method != 'REGISTER')
              .map((p) => p.method),
          ['CANCEL', 'ACK', 'BYE'],
        );
        expect(lab.client.calls, isEmpty);
        expect(lab.phones.first.closed, isTrue);
        unawaited(lab.dispose());
        clock.flushMicrotasks();
      });
    },
  );

  test(
    'logout ACKs and ends a racing 200 before the socket is closed',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      await lab.register();
      lab.client.dial('202');
      await settle();
      final invite = lab.sent.last;
      lab.reply(invite, 180);
      await settle();
      lab.onPacket = (p) {
        if (p.method == 'CANCEL') lab.reply(invite, 200, body: answer);
        if (p.method == 'BYE') lab.reply(p, 200);
      };
      await lab.client.unregister();
      expect(lab.sent.skip(2).map((p) => p.method), [
        'CANCEL',
        'ACK',
        'BYE',
        'REGISTER',
      ]);
      expect(lab.client.calls, isEmpty);
    },
  );

  test('hangup cannot suppress the ACK for an in-flight re-INVITE', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    await lab.register();
    final id = await lab.dial();
    final hold = expectLater(
      lab.client.setHeld(id, true),
      throwsA(isA<SipFailure>()),
    );
    await settle();
    final reinvite = lab.sent.last;
    final end = lab.client.hangUp(id);
    final bye = lab.sent.last;
    lab.reply(reinvite, 200, body: answer);
    lab.reply(bye, 200);
    await end;
    await hold;
    expect(
      lab.sent.any((p) => p.method == 'ACK' && p.seq == reinvite.seq),
      isTrue,
    );
  });

  test(
    'CANCEL during remote re-INVITE leaves the live dialog unchanged',
    () async {
      final lab = Lab();
      addTearDown(lab.dispose);
      await lab.register();
      await lab.dial();
      final invite = lab.sent[1];
      lab.phones.single.gate = Completer<void>();
      lab.incoming(
        'INVITE',
        id: invite.id,
        tag: invite.fromTag,
        seq: 7,
        body: offer.replaceFirst('sendrecv', 'inactive'),
      );
      await settle();
      lab.incoming('CANCEL', id: invite.id, tag: invite.fromTag, seq: 7);
      await settle();
      lab.phones.single.gate!.complete();
      await settle();
      expect(lab.sent.reversed.take(2).map((e) => e.code), [487, 200]);
      expect(lab.client.calls.single.remoteHeld, isFalse);
      expect(lab.phones.single.applied, answer);
    },
  );

  test('refer subscription survives BYE until the final NOTIFY', () async {
    final lab = Lab();
    addTearDown(lab.dispose);
    await lab.register();
    final id = await lab.dial();
    final transfer = lab.client.transfer(id, '203');
    final refer = lab.sent.last;
    lab.reply(refer, 202);
    await transfer;
    lab.incoming('BYE', id: refer.id, tag: refer.fromTag, seq: 2);
    await settle();
    expect(lab.client.calls, isEmpty);
    lab.incoming(
      'NOTIFY',
      id: refer.id,
      tag: refer.fromTag,
      seq: 3,
      extra: const [('Event', 'refer'), ('Content-Type', 'message/sipfrag')],
      body: 'SIP/2.0 200 OK\r\n',
    );
    await settle();
    expect(lab.sent.last.code, 200);
    expect(lab.events.whereType<TransferResult>().single.success, isTrue);
    expect(lab.phones.single.closed, isTrue);
  });
}
