import 'dart:async';

import 'account.dart';
import 'link.dart';
import 'model.dart';
import 'transport.dart';
import 'wire.dart';

/// Owns one registration and its socket. A stale completion cannot publish
/// a state or reuse credentials after an explicit stop.
final class RegistrationLine {
  RegistrationLine({
    required this.connector,
    required this.timeout,
    required this.keepAlive,
    required this.reconnectAttempts,
    required this.onState,
    required this.onRequest,
    required this.onLost,
  });

  final SipConnector connector;
  final Duration timeout;
  final Duration keepAlive;
  final int reconnectAttempts;
  final void Function(Registration) onState;
  final void Function(SipLink, Packet) onRequest;
  final Future<void> Function() onLost;

  Registration state = const Registration(RegistrationPhase.idle);
  SipLink? _link;
  SipAccount? _account;
  Timer? _timer;
  int _epoch = 0;
  int _retries = 0;
  int _seq = 0;
  String _id = '', _tag = '', _host = '';
  // A registrar may bind the contact before the first 200 arrives.
  bool _contactSent = false;
  bool _recoverable = false;
  Completer<void>? _connecting;
  Future<void>? _stopping;

  SipLink get ready {
    if (!state.isRegistered || _link == null) {
      throw const SipFailure(SipError.notRegistered);
    }
    return _link!;
  }

  void _emit(Registration next) {
    state = next;
    onState(next);
  }

  Future<void> start(SipAccount account) async {
    if (_stopping != null ||
        (state.phase != RegistrationPhase.idle &&
            state.phase != RegistrationPhase.failed)) {
      throw const SipFailure(SipError.invalidState);
    }
    _account = account;
    _host = '${token()}.invalid';
    _retries = 0;
    _recoverable = false;
    await _connect(++_epoch);
  }

  Future<void> _connect(int epoch) async {
    final account = _account!;
    final cancelled = Completer<void>();
    _connecting = cancelled;
    _emit(Registration(RegistrationPhase.connecting));
    try {
      final opening = Future.sync(() => connector(account.endpoint));
      // A late handshake still owns a socket, even after timeout or logout.
      unawaited(
        opening
            .then<void>((socket) async {
              if (cancelled.isCompleted || epoch != _epoch) {
                await socket.close();
              }
            })
            .catchError((Object _) {}),
      );
      final socket =
          await Future.any<SipTransport>([
            opening,
            cancelled.future.then<SipTransport>(
              (_) => throw const SipFailure(SipError.stopped),
            ),
          ]).timeout(
            timeout,
            onTimeout: () => throw const SipFailure(SipError.timeout),
          );
      if (epoch != _epoch) throw const SipFailure(SipError.stopped);
      _connecting = null;
      _id = token(16);
      _tag = token(8);
      _seq = 0;
      late final SipLink link;
      link = SipLink(
        account: account,
        transport: socket,
        timeout: timeout,
        localHost: _host,
        onRequest: (p) {
          if (identical(_link, link)) onRequest(link, p);
        },
        onLost: () {
          unawaited(_failure(epoch, const SipFailure(SipError.transport)));
        },
      );
      _link = link;
      link.listen(keepAlive);
      _emit(const Registration(RegistrationPhase.registering));
      await _register(epoch, link, account.expires);
    } catch (error) {
      if (!cancelled.isCompleted) cancelled.complete();
      if (identical(_connecting, cancelled)) _connecting = null;
      final failure = _failureOf(error);
      if (epoch == _epoch) await _failure(epoch, failure);
      throw failure;
    }
  }

  Future<Packet> _send(SipLink link, int expires) {
    final aor = link.account.addressOfRecord;
    final id = _id, tag = _tag;
    return link.request(
      () => link.build(
        method: 'REGISTER',
        uri: link.account.registrar,
        id: id,
        seq: ++_seq,
        from: '<$aor>;tag=$tag',
        to: '<$aor>',
        extra: [
          ('Contact', '${link.contact};expires=$expires'),
          ('Expires', '$expires'),
          ('Allow', allowed),
        ],
      ),
      onSend: (_) {
        if (expires > 0) _contactSent = true;
      },
      allowRetry: () =>
          identical(link, _link) && (expires == 0 || _stopping == null),
      deadline: expires == 0 ? const Duration(seconds: 2) : null,
    );
  }

  Future<void> _register(int epoch, SipLink link, int requested) async {
    var response = await _send(link, requested);
    _check(epoch);
    if (response.code == 423) {
      final min = int.tryParse(response.first('Min-Expires') ?? '');
      if (min != null && min > requested && min <= 86400) {
        requested = min;
        response = await _send(link, requested);
        _check(epoch);
      }
    }
    if (response.code != 200) {
      throw SipFailure(SipError.rejected, status: response.code);
    }
    final contacts = response.all('Contact').expand(splitList);
    final own = contacts.where((c) => c.contains(_host)).firstOrNull;
    final expires =
        (own == null ? null : parameter(own, 'expires')) ??
        response.first('Expires');
    final granted = expires == null ? requested : int.tryParse(expires);
    if (granted == null || granted <= 0) {
      throw const SipFailure(SipError.protocol);
    }
    final ttl = granted.clamp(1, 86400);
    _recoverable = true;
    _retries = 0;
    _timer?.cancel();
    _timer = Timer(Duration(milliseconds: ttl * 800), () {
      if (epoch != _epoch) return;
      unawaited(_refresh(epoch, link, requested));
    });
    _emit(Registration(RegistrationPhase.registered, expires: ttl));
  }

  Future<void> _refresh(int epoch, SipLink link, int expires) async {
    try {
      await _register(epoch, link, expires);
    } catch (error) {
      await _failure(epoch, _failureOf(error));
    }
  }

  void _check(int epoch) {
    if (epoch != _epoch) throw const SipFailure(SipError.stopped);
  }

  SipFailure _failureOf(Object error) =>
      error is SipFailure ? error : const SipFailure(SipError.transport);

  Future<void> _failure(int epoch, SipFailure failure) async {
    if (epoch != _epoch || _stopping != null) return;
    final next = ++_epoch;
    _timer?.cancel();
    final link = _link;
    _link = null;
    _contactSent = false;
    final retry =
        _recoverable &&
        _retries < reconnectAttempts &&
        (failure.kind == SipError.timeout ||
            failure.kind == SipError.transport ||
            (failure.status ?? 0) >= 500);
    if (!retry) _account = null;
    _emit(
      Registration(
        retry ? RegistrationPhase.reconnecting : RegistrationPhase.failed,
        failure: failure,
      ),
    );
    await Future.wait([if (link != null) link.close(failure), onLost()]);
    if (!retry || next != _epoch) return;
    final seconds = 1 << _retries.clamp(0, 4);
    _retries++;
    _timer = Timer(Duration(seconds: seconds), () {
      if (next != _epoch) return;
      unawaited(
        _connect(next).catchError((Object _) {
          /* reported through state */
        }),
      );
    });
  }

  Future<void> stop(Future<void> Function() endCalls) =>
      _stopping ??= _stop(endCalls).whenComplete(() {
        _stopping = null;
      });

  Future<void> _stop(Future<void> Function() endCalls) async {
    if (state.phase == RegistrationPhase.idle ||
        state.phase == RegistrationPhase.disposed) {
      return;
    }
    ++_epoch;
    _timer?.cancel();
    _connecting?.complete();
    _connecting = null;
    _emit(const Registration(RegistrationPhase.stopping));
    final link = _link;
    try {
      await endCalls();
      if (link != null && _contactSent) {
        try {
          final result = await _send(link, 0);
          if (result.code != 200) {
            throw SipFailure(SipError.rejected, status: result.code);
          }
        } on SipFailure catch (failure) {
          // A failed remote release must not keep the local device logged in.
          _emit(Registration(RegistrationPhase.stopping, failure: failure));
        }
      }
    } finally {
      _link = null;
      _account = null;
      _contactSent = false;
      _recoverable = false;
      await link?.close();
      _emit(const Registration(RegistrationPhase.idle));
    }
  }

  void markDisposed() => _emit(const Registration(RegistrationPhase.disposed));
}
