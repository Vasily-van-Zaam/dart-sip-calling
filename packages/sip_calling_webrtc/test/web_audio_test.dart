@TestOn('browser')
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:dart_webrtc/dart_webrtc.dart' show MediaStreamWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:sip_calling_webrtc/sip_calling_webrtc.dart';
import 'package:web/web.dart' as web;

/// Connect two independent clients without a PBX, account, TURN or microphone.
/// Only the registrar is simulated. The offer/answer, ICE, DTLS and audio
/// packets are produced and consumed by the browser.
class _Bridge implements SipTransport {
  final incoming = StreamController<String>();
  final methods = <String>[];
  late _Bridge peer;
  @override
  Stream<String> get messages => incoming.stream;

  @override
  void send(String packet) {
    final lines = packet.split('\r\n');
    final method = lines.first.split(' ').first;
    methods.add(method);
    if (method == 'REGISTER') {
      final fields = lines.where(
        (line) => RegExp(
          '^(From|To|Via|Call-ID|CSeq|Expires|Contact):',
        ).hasMatch(line),
      );
      incoming.add(
        'SIP/2.0 200 OK\r\n${fields.join('\r\n')}\r\nContent-Length: 0\r\n\r\n',
      );
    } else if (!peer.incoming.isClosed) {
      peer.incoming.add(packet);
    }
  }

  @override
  Future<void> close() => incoming.close();
}

class _Tone {
  _Tone(this.frequency);
  final double frequency;
  final context = web.AudioContext();
  late final oscillator = context.createOscillator();
  late final input = context.createMediaStreamDestination();
  final sink = Completer<web.AnalyserNode>();
  int opened = 0;
  int remoteTrackCount = 0;
  web.MediaStreamTrack? received;
  web.AnalyserNode? current;
  late final local = context.createAnalyser();
  final mutedOutput = web.HTMLAudioElement()
    ..muted = true
    ..autoplay = true;
  bool get muted => !input.stream.getAudioTracks().toDart.single.enabled;
  bool get released =>
      input.stream.getAudioTracks().toDart.single.readyState == 'ended';

  Future<MediaStreamWeb> open() async {
    opened++;
    oscillator.frequency.value = frequency;
    oscillator.connect(input);
    oscillator.connect(local);
    oscillator.start();
    return MediaStreamWeb(input.stream, 'local');
  }

  void listen(web.MediaStream stream) {
    remoteTrackCount++;
    received = stream.getAudioTracks().toDart.firstOrNull;
    mutedOutput.srcObject = stream;
    final source = context.createMediaStreamSource(stream);
    final analyser = context.createAnalyser();
    analyser.fftSize = 2048;
    final silent = context.createGain();
    silent.gain.value = 0;
    source.connect(analyser);
    analyser.connect(silent);
    silent.connect(context.destination);
    current = analyser;
    if (!sink.isCompleted) sink.complete(analyser);
  }

  Future<void> expectSilence() async {
    final bins = Uint8List(2048).toJS;
    int quiet = 0;
    for (int i = 0; i < 80; i++) {
      current!.getByteTimeDomainData(bins);
      final silent = bins.toDart.every((sample) => (sample - 128).abs() <= 3);
      quiet = silent ? quiet + 1 : 0;
      if (quiet >= 4) return;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
    fail('The receiver still has audio after mute');
  }

  Future<void> expectTone(double expected) async {
    final analyser = await sink.future.timeout(const Duration(seconds: 6));
    final bins = Uint8List(analyser.frequencyBinCount).toJS;
    double last = 0;
    for (int attempt = 0; attempt < 80; attempt++) {
      (current ?? analyser).getByteFrequencyData(bins);
      final data = bins.toDart;
      int peak = 0;
      for (int i = 1; i < data.length; i++) {
        if (data[i] > data[peak]) peak = i;
      }
      last = peak * context.sampleRate / analyser.fftSize;
      if (data[peak] > 40 && (last - expected).abs() < 55) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final localBins = Uint8List(local.frequencyBinCount).toJS;
    local.getByteFrequencyData(localBins);
    fail(
      'Expected $expected Hz, measured $last Hz. Audio context ${context.state}. '
      'Local has signal: ${localBins.toDart.any((n) => n > 40)}, remote tracks: $remoteTrackCount, remote state: ${received?.readyState}, muted: ${received?.muted}, audio active: ${!mutedOutput.paused}.',
    );
  }

  Future<void> close() async {
    mutedOutput.srcObject = null;
    if (opened > 0) oscillator.stop();
    await context.close().toDart;
  }
}

CallingClient _client(_Bridge signal, _Tone audio) => CallingClient(
  audio: WebRtcAudio(
    openInput: audio.open,
    onRemoteStream: (stream) =>
        audio.listen((stream as MediaStreamWeb).jsStream),
  ).create,
  connector: (_) async => signal,
  keepAlive: Duration.zero,
);

SipAccount _account(String user) => SipAccount(
  webSocketUrl: 'wss://edge.example.invalid/',
  addressOfRecord: 'sip:$user@test.invalid',
  password: 'fixture',
);

Future<CallInfo> _on(CallingClient client, CallPhase phase) => client.events
    .where((event) => event is CallInfo && event.phase == phase)
    .cast<CallInfo>()
    .first
    .timeout(const Duration(seconds: 13));

void main() {
  test(
    'late microphone result is discarded and parallel permission requests are blocked',
    () async {
      final gate = Completer<MediaStreamWeb>();
      final waiting = Completer<void>();
      final tone = _Tone(410);
      final first = WebRtcAudio(
        openInput: () {
          waiting.complete();
          return gate.future;
        },
      ).create((_) {});
      final second = WebRtcAudio(openInput: tone.open).create((_) {});
      addTearDown(() async {
        await Future.wait([first.close(), second.close()]);
        await tone.close();
      });
      final result = expectLater(
        first.createOffer(held: false),
        throwsA(
          isA<SipFailure>().having((e) => e.kind, 'kind', SipError.stopped),
        ),
      );
      await waiting.future;
      await first.close();
      await expectLater(
        second.createOffer(held: false),
        throwsA(isA<SipFailure>().having((e) => e.kind, 'kind', SipError.busy)),
      );
      expect(tone.opened, 0);
      gate.complete(await tone.open());
      await result;
      expect(tone.released, isTrue);
    },
  );
  test('browser sink attaches and removes the audio element', () async {
    final left = _Tone(440), right = _Tone(780);
    final first = WebRtcAudio(openInput: left.open).create((event) {
      expect(event, isNot(AudioSignal.failed));
    });
    final second = WebRtcAudio(openInput: right.open).create((event) {
      expect(event, isNot(AudioSignal.failed));
    });
    int playerCount() => web.document.querySelectorAll('audio').length;
    final count = playerCount();
    addTearDown(() async {
      await Future.wait([first.close(), second.close()]);
      await Future.wait([left.close(), right.close()]);
    });
    final offer = await first.createOffer(held: false);
    final answer = await second.createAnswer(offer, held: false);
    // The test PBX may return the shorter, WebRTC-compatible profile name.
    await first.applyAnswer(
      answer.replaceFirst('UDP/TLS/RTP/SAVPF', 'RTP/SAVPF'),
    );
    for (int i = 0; i < 50 && playerCount() < count + 2; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(playerCount(), count + 2);
    final elements = web.document.querySelectorAll('audio');
    final players = [
      for (var i = count; i < elements.length; i++)
        elements.item(i)! as web.HTMLAudioElement,
    ];
    for (
      int i = 0;
      i < 60 && players.any((p) => p.paused || p.currentTime == 0);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(players.every((p) => !p.paused && p.currentTime > 0), isTrue);
    await Future.wait([first.close(), second.close()]);
    expect(playerCount(), count);
    expect(left.released && right.released, isTrue);
  });
  test(
    'two clients exchange distinct synthesized tones, mute, hold, resume and hang up',
    () async {
      final leftSignal = _Bridge(), rightSignal = _Bridge();
      leftSignal.peer = rightSignal;
      rightSignal.peer = leftSignal;
      final leftTone = _Tone(440), rightTone = _Tone(780);
      final left = _client(leftSignal, leftTone),
          right = _client(rightSignal, rightTone);
      addTearDown(() async {
        await Future.wait([left.dispose(), right.dispose()]);
        await Future.wait([leftTone.close(), rightTone.close()]);
      });
      await Future.wait([
        left.register(_account('007')),
        right.register(_account('008')),
      ]);
      final ringing = _on(right, CallPhase.ringing);
      final a = left.dial('008');
      final b = (await ringing).id;
      expect(rightTone.opened, 0);
      final ready = Future.wait([
        _on(left, CallPhase.active),
        _on(right, CallPhase.active),
      ]);
      await right.answer(b);
      await ready;
      await Future.wait([leftTone.expectTone(780), rightTone.expectTone(440)]);
      await left.setMuted(a, true);
      expect(leftTone.muted, isTrue);
      await rightTone.expectSilence();
      await leftTone.expectTone(780);
      await left.setMuted(a, false);
      await rightTone.expectTone(440);
      expect(leftTone.muted, isFalse);
      await left.setHeld(a, true);
      expect(leftTone.muted, isTrue);
      expect(right.calls.single.remoteHeld, isTrue);
      await rightTone.expectSilence();
      await left.setHeld(a, false);
      expect(right.calls.single.remoteHeld, isFalse);
      await Future.wait([leftTone.expectTone(780), rightTone.expectTone(440)]);
      final done = Future.wait([
        _on(left, CallPhase.ended),
        _on(right, CallPhase.ended),
      ]);
      await left.hangUp(a);
      await done;
      expect(leftTone.released, isTrue);
      expect(rightTone.released, isTrue);
      expect(
        leftSignal.methods,
        containsAllInOrder(['REGISTER', 'INVITE', 'ACK', 'BYE']),
      );
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
