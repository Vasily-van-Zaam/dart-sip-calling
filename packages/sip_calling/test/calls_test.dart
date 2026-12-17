import 'dart:async';
import 'package:fake_async/fake_async.dart';
import 'package:sip_calling/sip_calling.dart';
import 'package:test/test.dart';

import 'lab.dart';

Matcher fails(SipError kind) =>
    throwsA(isA<SipFailure>().having((e) => e.kind, 'kind', kind));
List<CallInfo> ends(Lab lab) => lab.events
    .whereType<CallInfo>()
    .where((e) => e.phase == CallPhase.ended)
    .toList();

void main() {
  late Lab lab;
  late CallingClient client;
  setUp(() async {
    lab = Lab();
    client = lab.client;
    await lab.register();
  });
  tearDown(() async {
    await lab.dispose();
  });

  test(
    'outgoing 407 with ACK, proxy authorization, routing, duplicate 200, local BYE',
    () async {
      final id = client.dial('202');
      await settle();
      expect(lab.phones.length, 1);
      final first = lab.sent.last;
      expect(first.method, 'INVITE');
      expect(first.body, offer);
      lab.reply(
        first,
        407,
        extra: const [('Proxy-Authenticate', authChallenge)],
      );
      await settle();
      final ack = lab.sent[2], retry = lab.sent[3];
      expect(ack.method, 'ACK');
      expect(ack.branch, first.branch);
      expect(ack.seq, first.seq);
      expect(retry.method, 'INVITE');
      expect(retry.require('Proxy-Authorization'), contains('Digest '));
      expect(retry.id, first.id);
      expect(retry.seq, first.seq + 1);
      lab.reply(retry, 180);
      await settle();
      expect(client.calls.single.phase, CallPhase.ringing);
      void accepted() => lab.reply(
        retry,
        200,
        body: answer,
        extra: const [
          ('Record-Route', '<sip:near-peer;lr>, <sip:near-client;lr>'),
        ],
      );
      accepted();
      await settle();
      final okAck = lab.sent.last;
      expect(okAck.method, 'ACK');
      expect(okAck.seq, retry.seq);
      expect(okAck.uri, 'sip:peer@edge.example.test:443;transport=ws');
      expect(okAck.all('Route'), [
        '<sip:near-client;lr>',
        '<sip:near-peer;lr>',
      ]);
      expect(okAck.branch, isNot(retry.branch));
      expect(client.calls.single.phase, CallPhase.active);
      expect(lab.phones.single.applied, answer);
      accepted();
      await settle();
      expect(lab.sent.last.branch, okAck.branch);
      final end = client.hangUp(id);
      await settle();
      expect(lab.sent.last.method, 'BYE');
      expect(lab.sent.last.toTag, 'server');
      expect(lab.sent.last.uri, okAck.uri);
      lab.reply(lab.sent.last, 200);
      await end;
      await settle();
      expect(ends(lab).single.endReason, EndReason.localHangup);
      expect(client.calls, isEmpty);
      expect(client.registration.isRegistered, isTrue);
      expect(lab.phones.single.closed, isTrue);
      await expectLater(client.hangUp(id), fails(SipError.invalidState));
    },
  );

  test(
    'cancel before provisional waits, sends one matching CANCEL; 487 gets ACK',
    () async {
      final id = client.dial('202');
      await settle();
      final invite = lab.sent.last;
      await client.hangUp(id);
      expect(lab.sent.last.method, 'INVITE');
      lab.reply(invite, 100);
      lab.reply(invite, 180);
      await settle();
      final cancel = lab.sent.last;
      expect(cancel.method, 'CANCEL');
      expect(cancel.branch, invite.branch);
      expect(cancel.seq, invite.seq);
      expect(lab.sent.where((p) => p.method == 'CANCEL'), hasLength(1));
      lab.reply(cancel, 200);
      lab.reply(invite, 487);
      await settle();
      expect(lab.sent.last.method, 'ACK');
      expect(ends(lab).single.endReason, EndReason.cancelled);
      expect(lab.phones.single.closed, isTrue);
    },
  );

  test(
    '200 arriving after cancel triggers ACK then BYE, no media revival',
    () async {
      final id = client.dial('202');
      await settle();
      final invite = lab.sent.last;
      lab.reply(invite, 180);
      await settle();
      await client.hangUp(id);
      lab.reply(invite, 200, body: answer);
      await settle();
      expect(lab.sent.skip(2).map((p) => p.method), ['CANCEL', 'ACK', 'BYE']);
      lab.reply(lab.sent.last, 200);
      await settle();
      expect(ends(lab).single.endReason, EndReason.cancelled);
      expect(lab.phones.single.applied, isNull);
    },
  );

  test(
    'late microphone permission after hangup does not send INVITE',
    () async {
      lab.gate = Completer<void>();
      final id = client.dial('202');
      await client.hangUp(id);
      lab.gate!.complete();
      await settle();
      expect(lab.sent, hasLength(1));
      expect(ends(lab).single.endReason, EndReason.cancelled);
      expect(lab.phones.single.closed, isTrue);
    },
  );

  test(
    'remote busy and duplicate rejection are acknowledged once per packet',
    () async {
      client.dial('202');
      await settle();
      final invite = lab.sent.last;
      lab.reply(invite, 486);
      await settle();
      lab.reply(invite, 486);
      await settle();
      expect(lab.sent.where((p) => p.method == 'ACK'), hasLength(2));
      expect(ends(lab).single.endReason, EndReason.busy);
      expect(lab.phones.single.closed, isTrue);
    },
  );

  test(
    'incoming retransmit rings once and never opens microphone until answered',
    () async {
      final invite = lab.incoming('INVITE', body: offer);
      lab.inject(invite);
      await settle();
      final ringing = lab.sent.last;
      expect(ringing.code, 180);
      expect(lab.sent[1].toTag, ringing.toTag);
      final call = client.calls.single;
      expect(call.remoteUser, '202');
      expect(call.direction, CallDirection.incoming);
      expect(lab.phones, isEmpty);
      await client.answer(call.id);
      final ok = lab.sent.last;
      expect(ok.code, 200);
      expect(ok.body, answer);
      expect(ok.toTag, ringing.toTag);
      expect(lab.phones.single.applied, offer);
      lab.incoming('ACK', tag: ok.toTag);
      await settle();
      expect(client.calls.single.phase, CallPhase.active);
      lab.incoming('BYE', tag: 'another-party', seq: 2, branch: 'z9hG4bKwrong');
      await settle();
      expect(lab.sent.last.code, 481);
      expect(client.calls.single.phase, CallPhase.active);
      final bye = lab.incoming('BYE', tag: ok.toTag, seq: 2);
      lab.inject(bye);
      await settle();
      expect(lab.sent.last.code, 200);
      expect(ends(lab).single.endReason, EndReason.remoteHangup);
      expect(lab.phones.single.closed, isTrue);
    },
  );

  test(
    'reject, unanswered cancel, options and unknown methods open no media',
    () async {
      lab.incoming('INVITE', body: offer);
      await settle();
      await client.reject(client.calls.single.id);
      expect(lab.sent.last.code, 603);
      lab.incoming('INVITE', id: 'next', body: offer);
      lab.incoming('CANCEL', id: 'next');
      await settle();
      expect(lab.sent.reversed.take(3).map((p) => p.code), [487, 200, 180]);
      lab.incoming('OPTIONS', id: 'ping');
      lab.incoming('MESSAGE', id: 'unsolicited');
      lab.incoming('INVITE', id: 'no-media');
      lab.incoming(
        'INVITE',
        id: 'take-over',
        body: offer,
        extra: const [('Replaces', 'old')],
      );
      await settle();
      expect(lab.sent.reversed.take(4).map((p) => p.code), [
        403,
        488,
        405,
        200,
      ]);
      expect(client.calls, isEmpty);
      expect(lab.phones, isEmpty);
    },
  );

  test(
    'incoming CANCEL while microphone consent pending cannot be answered',
    () async {
      lab.gate = Completer<void>();
      lab.incoming('INVITE', body: offer);
      await settle();
      final pending = expectLater(
        client.answer(client.calls.single.id),
        fails(SipError.stopped),
      );
      lab.incoming('CANCEL');
      await settle();
      lab.gate!.complete();
      await pending;
      expect(lab.sent.last.code, 487);
      expect(lab.phones.single.closed, isTrue);
      expect(client.calls, isEmpty);
    },
  );

  test(
    'incoming answer failure returns 488, closes audio and redacts errors',
    () async {
      final other = Lab(reject: true);
      addTearDown(other.dispose);
      await other.register();
      other.incoming('INVITE', body: offer);
      await settle();
      await expectLater(
        other.client.answer(other.client.calls.single.id),
        fails(SipError.media),
      );
      expect(other.sent.last.code, 488);
      expect(other.phones.single.closed, isTrue);
    },
  );

  test('silently missing ACK times out, closes media and sends BYE', () {
    fakeAsync((clock) {
      final local = Lab();
      unawaited(local.register());
      clock.flushMicrotasks();
      local.incoming('INVITE', body: offer);
      clock.flushMicrotasks();
      unawaited(local.client.answer(local.client.calls.single.id));
      clock.elapse(const Duration(seconds: 6));
      expect(ends(local).single.endReason, EndReason.timeout);
      expect(local.sent.last.method, 'BYE');
      expect(local.phones.single.closed, isTrue);
      unawaited(local.dispose());
      clock.flushMicrotasks();
    });
  });
}
