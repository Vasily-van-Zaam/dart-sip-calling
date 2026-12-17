import 'dart:async';

import 'dialog.dart';
import 'link.dart';
import 'model.dart';
import 'wire.dart';

part 'call_controls.dart';

bool hasAudio(Packet p) =>
    p.first('Content-Type')?.split(';').first.trim().toLowerCase() ==
        'application/sdp' &&
    RegExp(r'^m=audio [1-9][0-9]* ', multiLine: true).hasMatch(p.body);

bool _remoteHold(String sdp) =>
    RegExp(r'^a=(sendonly|inactive)\s*$', multiLine: true).hasMatch(sdp);

/// One call, including its initial INVITE transaction. Only established
/// dialogs may execute in-dialog controls. The peer never selects a dial target.
final class CallLeg {
  CallLeg({
    required this.dialog,
    required this.direction,
    required this.peer,
    required this.audio,
    required this.ringingTimeout,
    required this.canSpeak,
    required this.onChange,
    required this.onTransfer,
  });

  final Dialog dialog;
  final CallDirection direction;
  final String peer;
  final AudioSessionFactory audio;
  final Duration ringingTimeout;
  final bool Function() canSpeak;
  final void Function(CallInfo) onChange;
  final void Function(TransferResult) onTransfer;
  final String handle = token();
  SipLink get _link => dialog.link;

  AudioSession? _media;
  CallPhase _phase = CallPhase.preparing;
  bool _connected = false, _playbackBlocked = false;
  bool _held = false,
      _remoteHeld = false,
      _muted = false,
      _offerPending = false,
      _muting = false;
  bool _provisional = false,
      _cancelled = false,
      _cancelSent = false,
      _established = false;
  Packet? _invite;
  int? _awaitAck;
  Timer? _timer;
  Timer? _transferTimer;
  int? _referSeq;
  TransferPhase _transfer = TransferPhase.none;
  Future<void>? _ending;
  Future<void>? _closing;
  Future<void>? _audioReleased;
  Future<void>? _dialOperation;
  Packet? _incomingUpdate;

  bool get isTalking => _phase == CallPhase.active;
  bool get _ended => _phase == CallPhase.ended;
  bool get occupiesAudio =>
      _ended ||
      (!(direction == CallDirection.incoming && _phase == CallPhase.ringing) &&
          (!_held || _offerPending));

  CallInfo get info => _snapshot();
  CallInfo _snapshot({EndReason? endReason, int? status}) => CallInfo(
    id: handle,
    direction: direction,
    remoteUser: peer,
    phase: _phase,
    held: _held,
    muted: _muted,
    playbackBlocked: _playbackBlocked,
    remoteHeld: _remoteHeld,
    transfer: _transfer,
    endReason: endReason,
    status: status,
  );

  void _emit(CallPhase next, {int? status}) {
    if (_ended) return;
    _phase = next;
    onChange(_snapshot(status: status));
  }

  Future<AudioSession> _openMedia() async {
    final session = audio(
      (signal) => scheduleMicrotask(() => _audioSignal(signal)),
    );
    _media = session;
    if (_muted) await session.setMuted(true).timeout(_link.timeout);
    if (_ended) throw const SipFailure(SipError.stopped);
    return session;
  }

  void _audioSignal(AudioSignal signal) {
    if (_ended || _phase == CallPhase.terminating) return;
    switch (signal) {
      case AudioSignal.connected:
        _connected = true;
        if (_phase == CallPhase.connecting) {
          _timer?.cancel();
          _emit(CallPhase.active);
        }
      case AudioSignal.failed:
        _mediaLost();
      case AudioSignal.playbackBlocked:
      case AudioSignal.playbackResumed:
        _playbackBlocked = signal == AudioSignal.playbackBlocked;
        _emit(_phase);
    }
  }

  void _sipReady({int? status}) {
    if (_connected) {
      _emit(CallPhase.active, status: status);
    } else {
      _emit(CallPhase.connecting, status: status);
      _timer = Timer(_link.timeout, _mediaLost);
    }
  }

  Future<void> resumePlayback() async {
    final session = _media;
    if (session == null ||
        !_playbackBlocked ||
        _ended ||
        _phase == CallPhase.terminating) {
      throw const SipFailure(SipError.invalidState);
    }
    try {
      await session.resumePlayback();
    } catch (_) {
      throw const SipFailure(SipError.media);
    }
  }

  void _mediaLost() {
    if (_ended || _phase == CallPhase.terminating) return;
    if (_established) {
      unawaited(_terminate(EndReason.mediaFailure));
    } else if (direction == CallDirection.incoming) {
      _replyInvite(488);
      unawaited(_finish(EndReason.mediaFailure));
    } else {
      unawaited(hangUp());
    }
  }

  Future<void> _releaseAudio() => _audioReleased ??= _closeMedia();

  Future<void> _closeMedia() async {
    final session = _media;
    _media = null;
    try {
      await session?.close();
    } catch (_) {}
  }

  Future<void> _finish(EndReason reason, {int? status}) {
    if (_ended) return _closing ?? Future<void>.value();
    _phase = CallPhase.ended;
    _timer?.cancel();
    // Keep ownership of the audio slot until capture really stops.
    return _closing = _releaseAudio().then((_) {
      onChange(_snapshot(endReason: reason, status: status));
    });
  }

  void dial(bool initiallyMuted) {
    _muted = initiallyMuted;
    _emit(CallPhase.preparing);
    _dialOperation = _startDial();
  }

  Future<void> _startDial() async {
    try {
      final session = await _openMedia();
      if (_ended) return;
      final offer = await session
          .createOffer(held: false)
          .timeout(_link.timeout);
      if (_ended) return;
      _emit(CallPhase.dialing);
      final result = await _link.request(
        () => dialog.request(
          'INVITE',
          extra: const [('Content-Type', 'application/sdp')],
          body: offer,
        ),
        // A challenged INVITE has already been ACKed. During remote
        // signing there is no active transaction to cancel.
        onSigning: () {
          _invite = null;
          _provisional = false;
        },
        onSend: (request) {
          _invite = request;
          _provisional = false;
        },
        onProgress: (response) {
          _provisional = true;
          if (_cancelled) {
            _sendCancel();
          } else if (response.code == 180 || response.code == 183) {
            _emit(CallPhase.ringing, status: response.code);
          }
        },
        allowRetry: () => !_cancelled && !_ended,
        onLateSuccess: dialog.dismissFork,
        ringingTimeout: ringingTimeout,
      );
      if (_ended) return;
      final code = result.code!;
      if (code >= 300) {
        await _finish(
          _cancelled
              ? EndReason.cancelled
              : code == 486 || code == 600
              ? EndReason.busy
              : EndReason.rejected,
          status: code,
        );
        return;
      }
      dialog.establish(result);
      dialog.ack(result);
      _established = true;
      if (_cancelled) {
        await _terminate(EndReason.cancelled);
        return;
      }
      if (!hasAudio(result)) {
        await _terminate(EndReason.mediaFailure);
        return;
      }
      _remoteHeld = _remoteHold(result.body);
      await _media!.applyAnswer(result.body).timeout(_link.timeout);
      if (!_ended && _phase != CallPhase.terminating) {
        _sipReady(status: code);
      }
    } on SipFailure catch (failure) {
      if (_ended) return;
      if (_established) {
        await _terminate(EndReason.mediaFailure);
        return;
      }
      if (failure.kind == SipError.timeout && _provisional) _sendCancel();
      await _finish(switch (failure.kind) {
        SipError.timeout => EndReason.timeout,
        SipError.transport => EndReason.transportLost,
        SipError.media => EndReason.mediaFailure,
        _ => EndReason.rejected,
      }, status: failure.status);
    } catch (_) {
      if (_ended) return;
      if (_established) {
        await _terminate(EndReason.mediaFailure);
        return;
      }
      await _finish(EndReason.mediaFailure);
    }
  }

  void ring(Packet invite) {
    _invite = invite;
    _replyInvite(180);
    _emit(CallPhase.ringing);
    _timer = Timer(ringingTimeout, () {
      if (_ended) return;
      _replyInvite(480);
      unawaited(_finish(EndReason.timeout));
    });
  }

  void _replyInvite(int code, {String body = ''}) => _link.reply(
    _invite!,
    code,
    localTag: dialog.localTag,
    extra: [
      if (code == 180 || code == 200) ('Contact', _link.contact),
      if (code == 200) ('Allow', allowed),
      if (body.isNotEmpty) ('Content-Type', 'application/sdp'),
    ],
    body: body,
  );

  Future<void> answer(bool initiallyMuted) async {
    _requireRinging();
    if (!canSpeak()) throw const SipFailure(SipError.busy);
    _timer?.cancel();
    _muted = initiallyMuted;
    _emit(CallPhase.answering);
    final invite = _invite!;
    try {
      final session = await _openMedia();
      if (_ended) throw const SipFailure(SipError.stopped);
      final sdp = await session
          .createAnswer(invite.body, held: false, cancelled: () => _ended)
          .timeout(_link.timeout);
      if (_ended) throw const SipFailure(SipError.stopped);
      _remoteHeld = _remoteHold(invite.body);
      _replyInvite(200, body: sdp);
      _established = true;
      _awaitAck = invite.seq;
      _timer = Timer(_link.timeout, () {
        if (!_ended) unawaited(_terminate(EndReason.timeout));
      });
    } catch (_) {
      if (_ended) throw const SipFailure(SipError.stopped);
      _replyInvite(488);
      await _finish(EndReason.mediaFailure);
      throw const SipFailure(SipError.media);
    }
  }

  void _requireRinging() {
    if (direction != CallDirection.incoming || _phase != CallPhase.ringing) {
      throw const SipFailure(SipError.invalidState);
    }
  }

  Future<void> reject() {
    _requireRinging();
    _replyInvite(603);
    return _finish(EndReason.declined);
  }

  Future<void> hangUp() async {
    if (_phase == CallPhase.terminating || _ended) return;
    if (_established) return _terminate(EndReason.localHangup);
    if (direction == CallDirection.incoming) {
      _replyInvite(603);
      return _finish(EndReason.declined);
    }
    _cancelled = true;
    if (_invite == null) return _finish(EndReason.cancelled);
    _emit(CallPhase.terminating);
    if (_provisional) _sendCancel();
    await _releaseAudio();
  }

  void _sendCancel() {
    if (_cancelSent || _ended) return;
    _cancelSent = true;
    final invite = _invite!;
    _link.send(_link.sameTransaction(invite, 'CANCEL'));
  }

  Future<void> _terminate(EndReason reason) => _ending ??= _sendBye(reason);

  Future<void> _sendBye(EndReason reason) async {
    if (_ended) return;
    _emit(CallPhase.terminating);
    final release = _releaseAudio();
    int? status;
    try {
      final result = await _link.request(
        () => dialog.request('BYE'),
        allowRetry: () => !_ended,
        deadline: const Duration(seconds: 2),
      );
      status = result.code;
    } on SipFailure catch (failure) {
      status = failure.status;
    }
    await _finish(reason, status: status);
    await release;
  }

  Future<void> release(EndReason reason) async {
    if (reason == EndReason.stopped && !_ended) {
      if (_established) {
        if (_phase != CallPhase.terminating) _link.send(dialog.request('BYE'));
      } else if (direction == CallDirection.incoming) {
        _replyInvite(480);
      } else if (_invite != null) {
        // Keep the transaction alive long enough to ACK/BYE a crossing 2xx.
        await hangUp();
        await _dialOperation?.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
      }
    }
    await _finish(reason);
  }

  void receive(Packet packet) {
    final method = packet.method;
    if (method == 'CANCEL') {
      final update = _incomingUpdate;
      if (update != null &&
          dialog.matches(packet) &&
          packet.seq == update.seq &&
          packet.branch == update.branch) {
        _incomingUpdate = null;
        _link.reply(packet, 200);
        _link.reply(update, 487);
        return;
      }
      final original = _invite;
      if (direction == CallDirection.incoming &&
          original != null &&
          packet.seq == original.seq &&
          packet.branch == original.branch &&
          packet.fromTag == original.fromTag) {
        _link.reply(packet, 200, localTag: dialog.localTag);
        if (!_established && !_ended) {
          _replyInvite(487);
          unawaited(_finish(EndReason.cancelled));
        }
      } else {
        _link.reply(packet, 481);
      }
      return;
    }
    if (!dialog.matches(packet)) {
      if (method != 'ACK') _link.reply(packet, 481);
      return;
    }
    if (method == 'ACK') {
      if (packet.seq == _awaitAck && _phase == CallPhase.answering) {
        _awaitAck = null;
        _timer?.cancel();
        _sipReady();
      }
      return;
    }
    if (packet.seq <= dialog.remoteSeq) {
      _link.reply(packet, 500);
      return;
    }
    dialog.remoteSeq = packet.seq;
    switch (method) {
      case 'BYE':
        _link.reply(packet, 200);
        unawaited(_finish(EndReason.remoteHangup));
      case 'INVITE':
        unawaited(_answerUpdate(packet));
      case 'NOTIFY':
        _notifyTransfer(packet);
      case 'INFO':
        _link.reply(packet, 415);
      case 'REFER':
        // Never follow an unsolicited destination on someone else's behalf.
        _link.reply(packet, 403);
      default:
        _link.reply(packet, 405, extra: const [('Allow', allowed)]);
    }
  }
}
