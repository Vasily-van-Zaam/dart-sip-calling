import 'package:flutter_test/flutter_test.dart';
import 'package:sip_calling_webrtc/sip_calling_webrtc.dart';
import 'package:sip_calling_webrtc/src/sdp.dart';

const prefix = 'v=0\r\n';
const media = 'm=audio 9 UDP/TLS/RTP/SAVPF 8\r\n';
const attrs =
    'a=fingerprint:sha-256 01:02:AB\r\na=ice-ufrag:demo\r\na=ice-pwd:fake-test-value\r\na=rtcp-mux\r\n';
const valid = '$prefix$media$attrs';
void main() {
  test('one protected audio line, including PBX compatibility profile', () {
    validateAudioSdp(valid);
    validateAudioSdp(valid.replaceFirst('UDP/TLS/RTP/SAVPF', 'RTP/SAVPF'));
    validateAudioSdp(
      valid.replaceFirst('UDP/TLS/RTP/SAVPF', 'TCP/DTLS/RTP/SAVPF'),
    );
    for (final value in [
      media,
      '$valid$media',
      valid.replaceFirst('audio', 'video'),
      valid.replaceFirst('UDP/TLS/RTP/SAVPF', 'RTP/AVP'),
      valid.replaceFirst('fingerprint', 'ignored'),
      '${valid}a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:fixture\r\n',
    ]) {
      expect(() => validateAudioSdp(value), throwsA(isA<SipFailure>()));
    }
  });
  test('no microphone on creation, invalid offer, or after close', () async {
    int opened = 0;
    final session = WebRtcAudio(
      openInput: () async {
        opened++;
        throw StateError('unexpected input');
      },
    ).create((_) {});
    await expectLater(
      session.createAnswer('invalid', held: false),
      throwsA(isA<SipFailure>()),
    );
    await session.close();
    await session.close();
    await expectLater(
      session.createOffer(held: false),
      throwsA(isA<SipFailure>()),
    );
    await expectLater(session.setMuted(true), throwsA(isA<SipFailure>()));
    expect(opened, 0);
    expect(
      () => WebRtcAudio(
        inputDeviceId: 'custom',
        openInput: () async {
          throw StateError('unreachable');
        },
      ),
      throwsArgumentError,
    );
    expect(
      () => WebRtcAudio(outputDeviceId: 'custom', onRemoteStream: (_) {}),
      throwsArgumentError,
    );
  });
  test('ICE server config is explicit and hides secrets', () {
    expect(() => IceServer(url: 'https://invalid'), throwsArgumentError);
    expect(
      () => IceServer(url: 'turn:turn.example.test', username: 'a'),
      throwsArgumentError,
    );
    final turn = IceServer(
      url: 'turns:turn.example.test:5349',
      username: 'u',
      credential: 'fake-password',
    );
    expect(turn.toString(), isNot(contains('fake-password')));
    expect(
      () => WebRtcAudio(gatherTimeout: Duration.zero),
      throwsArgumentError,
    );
  });
}
