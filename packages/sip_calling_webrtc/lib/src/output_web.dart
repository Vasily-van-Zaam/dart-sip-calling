import 'dart:js_interop';
import 'package:dart_webrtc/dart_webrtc.dart';
import 'package:sip_calling/sip_calling.dart';
import 'package:web/web.dart' as web;

/// Own the audio element so a rejected play promise reaches the host UI.
/// No prompt, user gesture or autoplay permission is simulated here.
final class AudioOutput {
  AudioOutput(this._report, this._deviceId);
  final String? _deviceId;
  final AudioListener _report;
  web.HTMLAudioElement? _element;
  int _revision = 0;
  bool _blocked = false;

  Future<void> attach(MediaStream stream) async {
    final element = _element ??= web.HTMLAudioElement()..style.display = 'none';
    if (!element.isConnected) web.document.body?.append(element);
    final revision = ++_revision;
    if (_deviceId != null) {
      await element.setSinkId(_deviceId).toDart;
      if (revision != _revision) return;
    }
    element.srcObject = (stream as MediaStreamWeb).jsStream;
    return resume();
  }

  Future<void> resume() async {
    final element = _element;
    if (element == null) throw const SipFailure(SipError.invalidState);
    final revision = ++_revision;
    try {
      await element.play().toDart;
      if (revision != _revision) return;
      if (_blocked) {
        _blocked = false;
        _report(AudioSignal.playbackResumed);
      }
    } catch (_) {
      if (revision == _revision) {
        _blocked = true;
        _report(AudioSignal.playbackBlocked);
      }
    }
  }

  Future<void> dispose() async {
    ++_revision;
    final element = _element;
    _element = null;
    if (element != null) {
      element.pause();
      element.srcObject = null;
      element.remove();
    }
  }
}
