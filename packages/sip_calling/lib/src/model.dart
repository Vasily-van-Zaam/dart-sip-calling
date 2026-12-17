/// A media session belongs to exactly one call. Creating the object must not
/// open the microphone. The client calls [AudioSession.close] even on failure.
typedef AudioSessionFactory = AudioSession Function(AudioListener report);
typedef AudioListener = void Function(AudioSignal signal);

/// A transport connection and browser playback permission are distinct.
enum AudioSignal { connected, failed, playbackBlocked, playbackResumed }

abstract interface class AudioSession {
  Future<String> createOffer({required bool held});

  /// On cancellation before commit, roll back and throw SipError.stopped.
  /// If the media changes were committed, report SipError.media instead.
  Future<String> createAnswer(
    String offer, {
    required bool held,
    bool Function()? cancelled,
  });

  /// Invoke immediately from a user gesture after a playbackBlocked signal.
  Future<void> resumePlayback();
  Future<void> applyAnswer(String answer);
  Future<void> rollback();
  Future<void> setMuted(bool muted);
  Future<void> close();
}

enum RegistrationPhase {
  idle,
  connecting,
  registering,
  registered,
  reconnecting,
  stopping,
  failed,
  disposed,
}

enum CallDirection { incoming, outgoing }

enum CallPhase {
  preparing,
  dialing,
  ringing,
  answering,

  /// SIP dialog established. Waiting for the encrypted media path.
  connecting,
  active,
  terminating,
  ended,
}

enum TransferPhase { none, pending, succeeded, failed }

enum EndReason {
  localHangup,
  remoteHangup,
  declined,
  cancelled,
  busy,
  timeout,
  mediaFailure,
  transportLost,
  rejected,
  stopped,
}

/// Distinguish client-side challenge checks from a rejected reply without
/// exposing the authentication header or the password.
enum AuthenticationIssue {
  missingChallenge,
  unsupportedChallenge,
  realmMismatch,
  rejectedResponse,
}

enum SipError {
  transport,
  timeout,
  protocol,
  authentication,
  rejected,
  media,
  stopped,
  notRegistered,
  invalidState,
  busy,
  disposed,
}

/// Errors intentionally omit transport exceptions, SIP headers, reason
/// phrases, SDP, remote URIs and secrets. [status] is the SIP response code.
final class SipFailure implements Exception {
  const SipFailure(this.kind, {this.status, this.authenticationIssue});
  final AuthenticationIssue? authenticationIssue;
  final SipError kind;
  final int? status;
  @override
  String toString() =>
      'SipFailure(${kind.name}${status == null ? '' : ', $status'})';
}

sealed class CallingEvent {
  const CallingEvent();
}

/// A failed initial registration completes the caller's future with the
/// same failure. Automatic recovery reports only through this stream.
final class Registration extends CallingEvent {
  const Registration(this.phase, {this.failure, this.expires});
  final RegistrationPhase phase;
  final SipFailure? failure;
  final int? expires;

  bool get isRegistered => phase == RegistrationPhase.registered;
}

/// Final REFER outcome. This can follow an ended call because the peer may
/// send BYE before it delivers the last NOTIFY. A timeout is not success.
final class TransferResult extends CallingEvent {
  const TransferResult(this.callId, this.success, this.status);
  final String callId;
  final bool success;
  final int? status;
}

/// Immutable call update. Terminal events stay on the event stream while
/// [CallingClient.calls] contains only live calls.
final class CallInfo extends CallingEvent {
  const CallInfo({
    required this.id,
    required this.direction,
    required this.remoteUser,
    required this.phase,
    this.held = false,
    this.remoteHeld = false,
    this.muted = false,
    this.playbackBlocked = false,
    this.transfer = TransferPhase.none,
    this.endReason,
    this.status,
  });

  /// Local opaque handle. Never use a phone number as a call identifier.
  final String id;
  final CallDirection direction;

  /// Unverified presentation from the peer, unsuitable for authorization.
  final String remoteUser;
  final CallPhase phase;
  final bool held;
  final bool remoteHeld;
  final bool muted;
  final bool playbackBlocked;
  final TransferPhase transfer;
  final EndReason? endReason;
  final int? status;

  @override
  String toString() => 'CallInfo(${direction.name}, ${phase.name})';
}
