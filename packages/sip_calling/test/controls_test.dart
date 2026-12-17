import 'dart:async';
import 'package:fake_async/fake_async.dart';
import 'package:sip_calling/sip_calling.dart';
import 'package:sip_calling/src/wire.dart';
import 'package:test/test.dart';

import 'lab.dart';

Matcher get failed => throwsA(isA<SipFailure>());

void main() {
  late Lab lab;
  late CallingClient client;
  late String first;
  late Packet original;
  setUp(() async {
    lab = Lab();
    client = lab.client;
    await lab.register();
    first = await lab.dial();
    original = lab.sent.firstWhere((p) => p.method == 'INVITE');
  });
  tearDown(() async {
    await lab.dispose();
  });
  Future<void> hold(bool value) async {
    final op = client.setHeld(first, value);
    await settle();
    expect(lab.sent.last.method, 'INVITE');
    expect(lab.sent.last.body, contains(value ? 'inactive' : 'sendrecv'));
    lab.reply(lab.sent.last, 200, body: answer);
    await op;
  }

  test(
    'local mute survives hold, DTMF validation never sends raw input',
    () async {
      await client.setMuted(first, true);
      expect(lab.phones.single.muted, isTrue);
      await hold(true);
      expect(client.calls.single.held, isTrue);
      await expectLater(client.sendDtmf(first, '1'), failed);
      await hold(false);
      expect(lab.phones.single.muted, isTrue);
      await client.setMuted(first, false);
      expect(lab.phones.single.muted, isFalse);
      for (final tone in ['*', '#', '1', 'A']) {
        final sent = client.sendDtmf(first, tone);
        await settle();
        expect(lab.sent.last.body, 'Signal=$tone\r\nDuration=160\r\n');
        expect(lab.sent.last.method, 'INFO');
        lab.reply(lab.sent.last, 200);
        await sent;
      }
      await expectLater(client.sendDtmf(first, '1\r\n2'), throwsArgumentError);
    },
  );

  test(
    'peer rejects hold, local SDP rolls back and the microphone is restored',
    () async {
      final op = client.setHeld(first, true);
      await settle();
      await expectLater(client.setHeld(first, true), failed);
      await expectLater(client.setMuted(first, false), failed);
      final reinvite = lab.sent.last;
      lab.reply(reinvite, 488);
      await expectLater(op, failed);
      expect(lab.sent.last.method, 'ACK');
      expect(client.calls.single.held, isFalse);
      expect(lab.phones.single.rollbacks, 1);
      expect(lab.phones.single.muted, isFalse);
    },
  );

  test(
    'remote re-INVITE and wrong party update, inbound transfer cannot dial',
    () async {
      lab.incoming(
        'INVITE',
        id: original.id,
        tag: original.fromTag,
        seq: 4,
        body: offer.replaceFirst('sendrecv', 'sendonly'),
      );
      await settle();
      expect(lab.sent.last.code, 200);
      expect(client.calls.single.remoteHeld, isTrue);
      lab.incoming(
        'REFER',
        id: original.id,
        tag: original.fromTag,
        seq: 5,
        extra: const [('Refer-To', '<sip:other@attacker.invalid>')],
      );
      await settle();
      expect(lab.sent.last.code, 403);
      expect(lab.phones, hasLength(1));
      lab.incoming(
        'INVITE',
        id: original.id,
        tag: 'wrong',
        seq: 7,
        body: offer,
      );
      await settle();
      expect(lab.sent.last.code, 481);
      expect(client.calls.single.remoteHeld, isTrue);
    },
  );

  test(
    'two calls require explicit hold, swap and consult then complete with NOTIFY',
    () async {
      expect(() => client.dial('202'), throwsA(isA<SipFailure>()));
      await hold(true);
      final second = await lab.dial('202');
      expect(client.calls, hasLength(2));
      expect(client.calls.first.remoteUser, client.calls.last.remoteUser);
      expect(first, isNot(second));
      expect(lab.phones.first.muted, isTrue);
      await expectLater(client.setHeld(first, false), failed);
      lab.incoming('INVITE', body: offer);
      await settle();
      expect(lab.sent.last.code, 486);
      lab.onPacket = (p) {
        if (p.method == 'INVITE') lab.reply(p, 200, body: answer);
        if (p.method == 'REFER') lab.reply(p, 202);
      };
      await client.swap(second, first);
      expect(client.calls.first.held, isFalse);
      expect(lab.phones.first.muted, isFalse);
      expect(lab.phones.last.muted, isTrue);
      await client.attendedTransfer(heldCall: second, consultation: first);
      final refer = lab.sent.last;
      expect(refer.method, 'REFER');
      expect(
        Uri.decodeComponent(refer.require('Refer-To')),
        contains(
          'Replaces=${original.id};to-tag=server;from-tag=${original.fromTag}',
        ),
      );
      expect(client.calls.last.transfer, TransferPhase.pending);
      void notify(int seq, int code, {int? eventId}) {
        lab.incoming(
          'NOTIFY',
          seq: seq,
          id: refer.id,
          tag: refer.fromTag,
          extra: [
            ('Event', 'refer;id=${eventId ?? refer.seq}'),
            ('Content-Type', 'message/sipfrag;version=2.0'),
          ],
          body: 'SIP/2.0 $code Status\r\n',
        );
      }

      notify(12, 200, eventId: 9000);
      await settle();
      expect(lab.sent.last.code, 481);
      notify(13, 180);
      await settle();
      expect(lab.sent.last.code, 200);
      expect(client.calls.last.transfer, TransferPhase.pending);
      notify(14, 200);
      await settle();
      expect(client.calls.last.transfer, TransferPhase.succeeded);
    },
  );

  test('REFER rejection and timeout never count as transfer success', () async {
    lab.onPacket = (p) {
      if (p.method == 'REFER') lab.reply(p, 403);
    };
    await expectLater(client.transfer(first, '004'), failed);
    expect(client.calls.single.transfer, TransferPhase.failed);
    expect(client.calls.single.phase, CallPhase.active);
    fakeAsync((clock) {
      final local = Lab();
      local.onPacket = (p) {
        if (p.method == 'INVITE') local.reply(p, 200, body: answer);
        if (p.method == 'REFER') local.reply(p, 202);
      };
      unawaited(local.register());
      clock.flushMicrotasks();
      final id = local.client.dial('002');
      clock.flushMicrotasks();
      unawaited(local.client.transfer(id, '004'));
      clock.flushMicrotasks();
      expect(local.client.calls.single.transfer, TransferPhase.pending);
      clock.elapse(const Duration(seconds: 95));
      expect(local.client.calls.single.transfer, TransferPhase.failed);
      unawaited(local.dispose());
      clock.flushMicrotasks();
    });
  });

  test('no line can accept another call until the first is held', () async {
    lab.incoming('INVITE', body: offer);
    await settle();
    final incoming = client.calls.last.id;
    await expectLater(client.answer(incoming), failed);
    expect(lab.phones.length, 1);
    await hold(true);
    await client.answer(incoming);
    expect(lab.phones.length, 2);
    await client.unregister();
    expect(lab.phones.every((phone) => phone.closed), isTrue);
    expect(client.calls, isEmpty);
  });
}
