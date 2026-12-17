import 'dart:async';

import 'package:sip_calling_webrtc/sip_calling_webrtc.dart';

/// Create this owner once per signed-in employee. No view or global state is
/// required. The host supplies the chosen account and owns the screen.
final class Phone {
  Phone(void Function(CallingEvent) render, {WebRtcAudio? media})
    : client = CallingClient(audio: (media ?? WebRtcAudio()).create) {
    _updates = client.events.listen(render);
  }

  final CallingClient client;
  late final StreamSubscription<CallingEvent> _updates;

  Future<void> connect({
    required String socket,
    required String sipAddress,
    required String sipPassword,
    String? authorizationUser,
    String? realm,
  }) async {
    await client.register(
      SipAccount(
        webSocketUrl: socket,
        addressOfRecord: sipAddress,
        authorizationUser: authorizationUser,
        password: sipPassword,
        realm: realm,
      ),
    );
  }

  /// Wire to an explicit press after the host has checked its dial rules.
  /// Do not also trigger a PBX callback for the same action.
  String onDialPressed(String number) => client.dial(number);
  Future<void> onAnswerPressed(String id) => client.answer(id);
  Future<void> onEnableSoundPressed(String id) => client.resumePlayback(id);

  Future<void> signOut() async {
    await _updates.cancel();
    await client.dispose();
  }
}

/// Safe to run without an account. No network request or microphone access.
Future<void> main() async {
  final phone = Phone((event) {
    switch (event) {
      case Registration(:final phase):
        assert(phase != RegistrationPhase.failed);
      case CallInfo(:final playbackBlocked):
        // Show a button bound to onEnableSoundPressed if playback is blocked.
        if (playbackBlocked) return;
      case TransferResult():
        // Display the result even if the original call already ended.
        break;
    }
  });
  await phone.signOut();
}
