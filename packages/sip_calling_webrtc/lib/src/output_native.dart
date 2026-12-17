import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:sip_calling/sip_calling.dart';

/// Native playback is owned by the platform WebRTC audio device.
final class AudioOutput {
  AudioOutput(AudioListener report, String? deviceId);
  Future<void> attach(MediaStream stream) async {}
  Future<void> resume() async {}
  Future<void> dispose() async {}
}
