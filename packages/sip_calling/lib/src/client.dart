import 'dart:async';

import 'account.dart';
import 'call_leg.dart';
import 'dialog.dart';
import 'link.dart';
import 'model.dart';
import 'registration.dart';
import 'transport.dart';
import 'wire.dart';

/// Owns one registration, its live dialogs and their audio sessions.
/// Use a separate instance per signed-in employee and dispose it on logout.
final class CallingClient {
  CallingClient({
    required AudioSessionFactory audio,
    SipConnector? connector,
    Duration timeout = const Duration(seconds: 15),
    Duration keepAlive = const Duration(seconds: 25),
    Duration ringingTimeout = const Duration(seconds: 90),
    int reconnectAttempts = 3,
    int maxCalls = 2,
  }) : _audio = audio,
       _limit = maxCalls,
       _ringingTimeout = ringingTimeout {
    if (maxCalls < 1 ||
        maxCalls > 16 ||
        reconnectAttempts < 0 ||
        timeout <= Duration.zero ||
        ringingTimeout <= Duration.zero ||
        keepAlive < Duration.zero) {
      throw ArgumentError('Invalid calling limits or timeout.');
    }
    _line = RegistrationLine(
      connector: connector ?? WebSocketSipTransport.connect,
      timeout: timeout,
      keepAlive: keepAlive,
      reconnectAttempts: reconnectAttempts,
      onState: _emit,
      onRequest: _receive,
      onLost: () => _release(EndReason.transportLost),
    );
  }

  final AudioSessionFactory _audio;
  final int _limit;
  final Duration _ringingTimeout;
  late final RegistrationLine _line;
  final _events = StreamController<CallingEvent>.broadcast();
  final _legs = <String, CallLeg>{};
  final _subscriptions = <String, CallLeg>{};
  Future<void>? _closing;

  /// Single immutable updates. Read [registration] and [calls] when attaching
  /// a new view. No credentials, packet strings or audio objects are exposed.
  Stream<CallingEvent> get events => _events.stream;
  Registration get registration => _line.state;
  List<CallInfo> get calls =>
      List.unmodifiable(_legs.values.map((leg) => leg.info));

  Future<void> register(SipAccount account) async {
    _checkOpen();
    await _line.start(account);
  }

  /// Ends calls and releases only this client's contact.
  Future<void> unregister() => _line.stop(() => _release(EndReason.stopped));

  Future<void> dispose() => _closing ??= _dispose();

  Future<void> _dispose() async {
    await unregister();
    _line.markDisposed();
    await _events.close();
  }

  /// Returns a local handle as soon as the call is created. Listen for
  /// ringing, media errors and termination on [events].
  String dial(String number, {bool initiallyMuted = false}) {
    _checkOpen();
    final link = _line.ready;
    final target = link.account.target(number);
    if (_legs.length >= _limit || !_freeAudio()) {
      throw const SipFailure(SipError.busy);
    }
    final leg = _attach(
      Dialog.outbound(link, target),
      CallDirection.outgoing,
      number,
    );
    leg.dial(initiallyMuted);
    return leg.handle;
  }

  Future<void> answer(String id, {bool initiallyMuted = false}) async =>
      _find(id).answer(initiallyMuted);

  Future<void> resumePlayback(String id) => _find(id).resumePlayback();
  Future<void> reject(String id) async => _find(id).reject();
  Future<void> hangUp(String id) async => _find(id).hangUp();
  Future<void> setMuted(String id, bool muted) async =>
      _find(id).setMuted(muted);
  Future<void> setHeld(String id, bool held) async => _find(id).setHeld(held);

  /// Sends one DTMF tone via SIP INFO (application/dtmf-relay).
  Future<void> sendDtmf(String id, String tone) async =>
      _find(id).sendDtmf(tone);

  /// REFER acceptance alone does not mean success. The call's transfer state
  /// changes on a final NOTIFY or on timeout. No target is redialled.
  Future<void> transfer(String id, String number) async {
    final leg = _find(id);
    return leg.transfer(leg.dialog.link.account.target(number));
  }

  Future<void> attendedTransfer({
    required String heldCall,
    required String consultation,
  }) async {
    final first = _find(heldCall), second = _find(consultation);
    if (first == second ||
        !first.info.held ||
        !second.isTalking ||
        second.info.held) {
      throw const SipFailure(SipError.invalidState);
    }
    final target = addressUri(second.dialog.remote);
    final replaces = Uri.encodeComponent(second.dialog.replaces);
    await first.transfer('$target?Replaces=$replaces');
  }

  /// Hold the active party first. Resume it if switching fails while both
  /// dialogs still exist. Never activate two microphones at the same time.
  Future<void> swap(String active, String held) async {
    final first = _find(active), second = _find(held);
    if (first == second ||
        !first.isTalking ||
        !second.isTalking ||
        first.info.held ||
        !second.info.held) {
      throw const SipFailure(SipError.invalidState);
    }
    await first.setHeld(true);
    try {
      await second.setHeld(false);
    } catch (_) {
      if (first.isTalking && _freeAudio(first)) {
        try {
          await first.setHeld(false);
        } on SipFailure catch (_) {}
      }
      rethrow;
    }
  }

  bool _freeAudio([CallLeg? except]) =>
      !_legs.values.any((leg) => leg != except && leg.occupiesAudio);

  void _checkOpen() {
    if (_closing != null) throw const SipFailure(SipError.disposed);
  }

  CallLeg _find(String id) {
    _checkOpen();
    return _legs[id] ?? (throw const SipFailure(SipError.invalidState));
  }

  void _emit(CallingEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  CallLeg _attach(Dialog dialog, CallDirection direction, String peer) {
    late final CallLeg leg;
    leg = CallLeg(
      dialog: dialog,
      direction: direction,
      peer: peer,
      audio: _audio,
      ringingTimeout: _ringingTimeout,
      canSpeak: () => _freeAudio(leg),
      onTransfer: (result) {
        _subscriptions.remove(leg.handle);
        _emit(result);
      },
      onChange: (update) {
        if (update.phase == CallPhase.ended) {
          _legs.remove(leg.handle);
          if (update.transfer == TransferPhase.pending) {
            _subscriptions[leg.handle] = leg;
          }
        }
        _emit(update);
      },
    );
    _legs[leg.handle] = leg;
    return leg;
  }

  void _receive(SipLink link, Packet request) {
    if (request.method == 'OPTIONS') {
      link.reply(request, 200, localTag: token(8), extra: [('Allow', allowed)]);
      return;
    }
    if (request.method == 'NOTIFY') {
      final subscription = _subscriptions.values
          .where((c) => c.dialog.matches(request))
          .firstOrNull;
      if (subscription != null) {
        subscription.receive(request);
        return;
      }
    }
    final existing = _legs.values
        .where((c) => c.dialog.id == request.id)
        .firstOrNull;
    if (existing != null) {
      existing.receive(request);
      return;
    }
    if (request.method == 'ACK') return;
    if (request.method != 'INVITE' || request.toTag != null) {
      final inDialog = const {
        'INVITE',
        'CANCEL',
        'BYE',
        'NOTIFY',
        'INFO',
      }.contains(request.method);
      link.reply(
        request,
        inDialog ? 481 : 405,
        localTag: token(8),
        extra: [('Allow', allowed)],
      );
      return;
    }
    if (!registration.isRegistered || _closing != null) {
      link.reply(request, 480, localTag: token(8));
      return;
    }
    if (_legs.length >= _limit) {
      link.reply(request, 486, localTag: token(8));
      return;
    }
    if (request.first('Replaces') != null) {
      link.reply(request, 403, localTag: token(8));
      return;
    }
    if (!hasAudio(request)) {
      link.reply(request, 488, localTag: token(8));
      return;
    }
    final dialog = Dialog.inbound(link, request);
    final leg = _attach(
      dialog,
      CallDirection.incoming,
      userPart(request.require('From')),
    );
    leg.ring(request);
  }

  Future<void> _release(EndReason reason) async {
    await Future.wait(_legs.values.toList().map((leg) => leg.release(reason)));
    for (final subscription in _subscriptions.values.toList()) {
      subscription.stopTransfer();
    }
  }
}
