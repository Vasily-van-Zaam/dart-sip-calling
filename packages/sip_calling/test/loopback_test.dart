@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:sip_calling/sip_calling.dart';
import 'package:sip_calling/src/wire.dart';
import 'package:test/test.dart';

import 'lab.dart';

void main() {
  test(
    'loopback WebSocket negotiates sip, exchanges text and binary, dials and releases',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final received = <Packet>[];
      final sockets = <WebSocket>[];
      addTearDown(() async {
        for (final socket in sockets) {
          await socket.close();
        }
      });
      final ended = Completer<void>();
      server.listen((request) async {
        expect(request.uri.path, '/phone');
        final socket = await WebSocketTransformer.upgrade(
          request,
          protocolSelector: (offers) {
            expect(offers, contains('sip'));
            return 'sip';
          },
        );
        sockets.add(socket);
        socket.listen((dynamic raw) {
          if (raw == '\r\n') {
            if (!ended.isCompleted) ended.complete();
            return;
          }
          final packet = Packet.parse(raw as String);
          received.add(packet);
          switch (packet.method) {
            case 'REGISTER':
              if (packet.first('Authorization') == null) {
                socket.add(
                  packet
                      .reply(
                        401,
                        localTag: 'r',
                        extra: const [('WWW-Authenticate', authChallenge)],
                      )
                      .encode(),
                );
              } else {
                socket.add(
                  utf8.encode(
                    packet
                        .reply(
                          200,
                          localTag: 'r',
                          extra: [('Contact', packet.require('Contact'))],
                        )
                        .encode(),
                  ),
                );
              }
            case 'INVITE':
              socket.add(packet.reply(180, localTag: 'c').encode());
              socket.add(
                packet
                    .reply(
                      200,
                      localTag: 'c',
                      extra: const [
                        ('Contact', remoteContact),
                        ('Content-Type', 'application/sdp'),
                      ],
                      body: answer,
                    )
                    .encode(),
              );
            case 'ACK':
              socket.add('\r\n\r\n');
            case 'BYE':
              socket.add(packet.reply(200).encode());
            default:
              fail('unexpected command');
          }
        });
      });
      final client = CallingClient(audio: Phone.new, keepAlive: Duration.zero);
      addTearDown(client.dispose);
      await client.register(
        account(url: 'ws://127.0.0.1:${server.port}/phone'),
      );
      final active = client.events.firstWhere(
        (e) => e is CallInfo && e.phase == CallPhase.active,
      );
      final id = client.dial('002');
      await active.timeout(const Duration(seconds: 3));
      await ended.future.timeout(const Duration(seconds: 3));
      await client.hangUp(id);
      await client.unregister();
      expect(received.map((e) => e.method), [
        'REGISTER',
        'REGISTER',
        'INVITE',
        'ACK',
        'BYE',
        'REGISTER',
        'REGISTER',
      ]);
      expect(received.last.first('Expires'), '0');
      expect(received.first.require('Via'), startsWith('SIP/2.0/WS '));
      expect(received.every((p) => p.first('X-Force') == null), isTrue);
    },
  );

  test('refuses WebSocket without agreement on sip subprotocol', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((dynamic data) {
        fail('SIP sent without a negotiated protocol');
      });
    });
    final client = CallingClient(audio: Phone.new);
    addTearDown(client.dispose);
    await expectLater(
      client.register(account(url: 'ws://127.0.0.1:${server.port}/')),
      throwsA(isA<SipFailure>()),
    );
    expect(client.registration.phase, RegistrationPhase.failed);
  });
}
