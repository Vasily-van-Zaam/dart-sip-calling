import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:sip_calling/sip_calling.dart';

import 'output_native.dart' if (dart.library.js_interop) 'output_web.dart';
import 'sdp.dart';

/// An optional STUN/TURN service supplied by the host. No public ICE servers
/// are contacted by default. Keep TURN credentials short-lived.
final class IceServer {
  IceServer({required this.url, this.username, this.credential}) {
    if (!RegExp(r'^(stun|stuns|turn|turns):[^\s@/]+$').hasMatch(url) ||
        (username == null) != (credential == null)) {
      throw ArgumentError('Invalid ICE server configuration.');
    }
  }

  final String url;
  final String? username;
  final String? credential;
  Map<String, dynamic> _configuration() => <String, dynamic>{
    'urls': url,
    if (username != null) 'username': username,
    if (credential != null) 'credential': credential,
  };
}

/// Pass [create] to CallingClient. Each instance returned by [openInput]
/// belongs to a single call and will be stopped and disposed on release.
/// [onRemoteStream] replaces the default browser player for a custom sink.
/// Native WebRTC uses the OS call audio route.
final class WebRtcAudio {
  WebRtcAudio({
    List<IceServer> iceServers = const [],
    this.gatherTimeout = const Duration(seconds: 7),
    this.openInput,
    this.onRemoteStream,
    this.inputDeviceId,
    this.outputDeviceId,
  }) : _servers = List.unmodifiable(iceServers) {
    if ((openInput != null && inputDeviceId != null) ||
        (onRemoteStream != null && outputDeviceId != null)) {
      throw ArgumentError(
        'Choose a device or supply a custom stream, not both.',
      );
    }
    if (gatherTimeout <= Duration.zero) {
      throw ArgumentError('Invalid ICE timeout.');
    }
  }

  final List<IceServer> _servers;
  final Duration gatherTimeout;

  /// Device choice for new sessions. Permission and available routes depend
  /// on the host. A null value leaves the platform default untouched.
  final String? inputDeviceId;
  final String? outputDeviceId;

  /// A browser can hide labels until microphone access has been granted.
  static Future<List<({String id, String label, bool input})>> devices() async {
    final devices = await navigator.mediaDevices.enumerateDevices();
    return [
      for (final device in devices)
        if (device.kind == 'audioinput' || device.kind == 'audiooutput')
          (
            id: device.deviceId,
            label: device.label,
            input: device.kind == 'audioinput',
          ),
    ];
  }

  final Future<MediaStream> Function()? openInput;
  final void Function(MediaStream)? onRemoteStream;

  AudioSession create(AudioListener report) => _Audio(this, report);
}

final class _Audio implements AudioSession {
  _Audio(this._settings, this._report);
  // A platform permission dialog cannot be cancelled by closing a call.
  // Reserve only the request, never a global microphone stream.
  static bool _capturePending = false;

  final WebRtcAudio _settings;
  final AudioListener _report;
  RTCPeerConnection? _peer;
  MediaStream? _input;
  MediaStream? _remoteWrapper;
  late final _player = AudioOutput(_report, _settings.outputDeviceId);
  bool _answering = false;
  bool _closed = false;
  bool _muted = false;
  bool _held = false;
  bool _pendingHold = false;
  bool _notified = false;
  Completer<void>? _gather;
  Timer? _disconnected;
  Future<void>? _release;

  void _check() {
    if (_closed) throw const SipFailure(SipError.stopped);
  }

  void _fail() {
    if (_closed || _notified) return;
    _notified = true;
    _report(AudioSignal.failed);
  }

  Future<RTCPeerConnection> _open() async {
    _check();
    final current = _peer;
    if (current != null) return current;
    final peer = await createPeerConnection({
      'sdpSemantics': 'unified-plan',
      'iceServers': _settings._servers.map((s) => s._configuration()).toList(),
    });
    if (_closed) {
      await _disposePeer(peer);
      throw const SipFailure(SipError.stopped);
    }
    _peer = peer;
    peer.onConnectionState = (state) {
      _disconnected?.cancel();
      if (_closed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _report(AudioSignal.connected);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _fail();
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _disconnected = Timer(const Duration(seconds: 10), _fail);
      }
    };
    peer.onTrack = (event) {
      if (_closed || event.track.kind != 'audio') return;
      unawaited(
        _play(event).catchError((Object _) {
          _fail();
        }),
      );
    };

    if (_capturePending) throw const SipFailure(SipError.busy);
    _capturePending = true;
    final MediaStream stream;
    try {
      if (!kIsWeb) {
        final input = _settings.inputDeviceId;
        if (input != null) await Helper.selectAudioInput(input);
        _check();
      }
      stream =
          await (_settings.openInput?.call() ??
              navigator.mediaDevices.getUserMedia(<String, dynamic>{
                'audio': <String, dynamic>{
                  if (kIsWeb && _settings.inputDeviceId != null)
                    'deviceId': {'exact': _settings.inputDeviceId},
                  'echoCancellation': true,
                  'noiseSuppression': true,
                },
                'video': false,
              }));
      if (_closed) {
        await _stop(stream);
        throw const SipFailure(SipError.stopped);
      }
      _input = stream;
    } finally {
      _capturePending = false;
    }
    if (stream.getAudioTracks().length != 1 ||
        stream.getVideoTracks().isNotEmpty) {
      throw const SipFailure(SipError.media);
    }
    final output = _settings.outputDeviceId;
    if (!kIsWeb && output != null) {
      await Helper.selectAudioOutput(output);
      _check();
    }
    final track = stream.getAudioTracks().single;
    track.enabled = !_muted && !_answering && !_held;
    track.onEnded = _fail;
    await peer.addTrack(track, stream);
    _check();
    return peer;
  }

  Future<void> _play(RTCTrackEvent event) async {
    if (!kIsWeb && _settings.onRemoteStream == null) return;
    final MediaStream remote;
    if (event.streams.isNotEmpty) {
      remote = event.streams.first;
    } else {
      final wrapper = await createLocalMediaStream('remote-audio');
      if (_closed) {
        await wrapper.dispose();
        return;
      }
      await _remoteWrapper?.dispose();
      _remoteWrapper = wrapper;
      await wrapper.addTrack(event.track);
      remote = wrapper;
    }
    if (_closed) return;
    if (_settings.onRemoteStream case final listener?) {
      listener(remote);
      return;
    }
    await _player.attach(remote);
  }

  @override
  Future<void> resumePlayback() {
    _check();
    return _player.resume();
  }

  Future<void> _direction(RTCPeerConnection peer, bool held) async {
    for (final transceiver in await peer.getTransceivers()) {
      await transceiver.setDirection(
        held ? TransceiverDirection.Inactive : TransceiverDirection.SendRecv,
      );
    }
    _check();
  }

  @override
  Future<String> createOffer({required bool held}) async {
    final peer = await _open();
    _pendingHold = held;
    await _direction(peer, held);
    return _local(peer, await peer.createOffer());
  }

  @override
  Future<void> applyAnswer(String answer) async {
    _check();
    validateAudioSdp(answer);
    final peer = _peer;
    if (peer == null) throw const SipFailure(SipError.invalidState);
    await peer.setRemoteDescription(RTCSessionDescription(answer, 'answer'));
    _check();
    _held = _pendingHold;
  }

  @override
  Future<String> createAnswer(
    String offer, {
    required bool held,
    bool Function()? cancelled,
  }) async {
    validateAudioSdp(offer);
    final peer = await _open();
    if (cancelled?.call() == true) throw const SipFailure(SipError.stopped);
    // Mute while changing the sending direction, especially if a remote
    // resume is cancelled during WebRTC's asynchronous SDP commit.
    _answering = true;
    _updateTrack();
    await peer.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    await _direction(peer, held);
    final answer = await peer.createAnswer();
    if (cancelled?.call() == true) {
      await peer.setRemoteDescription(RTCSessionDescription('', 'rollback'));
      await _direction(peer, _held);
      _answering = false;
      _updateTrack();
      throw const SipFailure(SipError.stopped);
    }
    final sdp = await _local(peer, answer);
    // A committed local answer is stable and cannot be rolled back.
    // The core closes the dialog on this path, with the sender muted.
    if (cancelled?.call() == true) throw const SipFailure(SipError.media);
    _held = held;
    _answering = false;
    _updateTrack();
    return sdp;
  }

  Future<String> _local(
    RTCPeerConnection peer,
    RTCSessionDescription description,
  ) async {
    _check();
    final gather = Completer<void>();
    _gather = gather;
    peer.onIceGatheringState = (state) {
      if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !gather.isCompleted) {
        gather.complete();
      }
    };
    try {
      await peer.setLocalDescription(description);
      _check();
      if (await peer.getIceGatheringState() !=
          RTCIceGatheringState.RTCIceGatheringStateComplete) {
        await gather.future.timeout(
          _settings.gatherTimeout,
          onTimeout: () => throw const SipFailure(SipError.media),
        );
      }
      _check();
      final sdp = (await peer.getLocalDescription())?.sdp;
      if (sdp == null || !sdp.contains('a=candidate:')) {
        throw const SipFailure(SipError.media);
      }
      validateAudioSdp(sdp);
      return sdp;
    } finally {
      peer.onIceGatheringState = null;
      _gather = null;
    }
  }

  @override
  Future<void> rollback() async {
    _check();
    final peer = _peer;
    if (peer == null) throw const SipFailure(SipError.invalidState);
    await peer.setLocalDescription(RTCSessionDescription('', 'rollback'));
    await _direction(peer, _held);
    _pendingHold = _held;
  }

  @override
  Future<void> setMuted(bool muted) async {
    _check();
    _muted = muted;
    _updateTrack();
  }

  void _updateTrack() {
    for (final track in _input?.getAudioTracks() ?? <MediaStreamTrack>[]) {
      track.enabled = !_muted && !_held && !_answering && !_closed;
    }
  }

  @override
  Future<void> close() => _release ??= _close();

  Future<void> _close() async {
    _closed = true;
    _disconnected?.cancel();
    final gather = _gather;
    if (gather != null && !gather.isCompleted) gather.complete();
    final peer = _peer;
    _peer = null;
    final input = _input;
    _input = null;

    final wrapper = _remoteWrapper;
    _remoteWrapper = null;
    await Future.wait([
      if (input != null) _stop(input),
      if (peer != null) _disposePeer(peer),
      _player.dispose(),
      if (wrapper != null) wrapper.dispose(),
    ]);
  }

  Future<void> _stop(MediaStream stream) async {
    try {
      await Future.wait(
        stream.getTracks().map((t) async {
          t.onEnded = null;
          t.enabled = false;
          await t.stop();
        }),
      );
    } finally {
      await stream.dispose();
    }
  }

  Future<void> _disposePeer(RTCPeerConnection peer) async {
    peer.onConnectionState = null;
    peer.onTrack = null;
    try {
      await peer.close();
    } finally {
      await peer.dispose();
    }
  }
}
