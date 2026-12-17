import 'dart:async';

import 'account.dart';
import 'digest.dart';
import 'model.dart';
import 'transport.dart';
import 'wire.dart';

const allowed = 'INVITE, ACK, CANCEL, BYE, OPTIONS, INFO, REFER, NOTIFY';

typedef _Key = (String, int, String, String);
_Key _key(Packet p) => (p.id, p.seq, p.method, p.branch);

/// A reliable SIP transport. Pending requests, challenge counters and
/// retransmission caches never cross a connection boundary.
final class SipLink {
  SipLink({
    required this.account,
    required SipTransport transport,
    required this.timeout,
    required this.onRequest,
    required this.onLost,
    required this.localHost,
  }) : _transport = transport,
       _digest = Digest(account);

  final SipAccount account;
  final Duration timeout;
  final String localHost;
  final SipTransport _transport;
  final Digest _digest;
  final void Function(Packet) onRequest;
  final void Function() onLost;
  final _pending = <_Key, _Pending>{};
  final _replies = <_Key, Packet>{};
  final _acks = <(_Key, String?), Packet>{};
  final _retiredInvites = <_Key, (Packet, void Function(Packet))>{};
  final _expiries = <(Object, Object), Timer>{};
  StreamSubscription<String>? _subscription;
  Timer? _keepAlive;
  bool _closed = false;

  String get contact => '<sip:${account.user}@$localHost;transport=ws>';

  void listen(Duration keepAlive) {
    _subscription = _transport.messages.listen(
      _receive,
      onDone: _lost,
      onError: (Object _) => _lost(),
      cancelOnError: true,
    );
    if (keepAlive > Duration.zero) {
      _keepAlive = Timer.periodic(keepAlive, (_) => _write('\r\n\r\n'));
    }
  }

  Packet build({
    required String method,
    required String uri,
    required String id,
    required String from,
    required String to,
    required int seq,
    List<Header> extra = const [],
    String body = '',
    String? via,
  }) {
    final transport = account.endpoint.scheme == 'wss' ? 'WSS' : 'WS';
    return Packet('$method $uri SIP/2.0', [
      (
        'Via',
        via ?? 'SIP/2.0/$transport $localHost;branch=z9hG4bK${token()};rport',
      ),
      ('Max-Forwards', '70'),
      ('From', from),
      ('To', to),
      ('Call-ID', id),
      ('CSeq', '$seq $method'),
      ('User-Agent', 'DartSipCalling/0.2'),
      ...extra,
    ], body);
  }

  /// Each challenge starts a fresh transaction. Never retry a rejected
  /// credential repeatedly. The caller owns the dialog CSeq counter.
  Future<Packet> request(
    Packet Function() build, {
    void Function(Packet)? onSend,
    void Function()? onSigning,
    void Function(Packet)? onProgress,
    void Function(Packet)? onLateSuccess,
    bool Function()? allowRetry,
    Duration? deadline,
    Duration? ringingTimeout,
    bool authenticate = true,
  }) async {
    final challenges = <int, Packet>{};
    final refreshed = <int>{};
    Packet? previousRequest;
    void requireCurrent() {
      if (_closed || (challenges.isNotEmpty && !(allowRetry?.call() ?? true))) {
        throw const SipFailure(SipError.stopped);
      }
    }

    while (true) {
      final signatures = <Header>[];
      requireCurrent();
      if (previousRequest case final prior?) {
        onSigning?.call();
        for (final challenge in challenges.values) {
          requireCurrent();
          signatures.add(
            await _digest
                .authorize(challenge, prior.method, prior.uri!)
                .timeout(
                  deadline ?? timeout,
                  onTimeout: () => throw const SipFailure(SipError.timeout),
                ),
          );
        }
        requireCurrent();
      }
      // Assign CSeq only when ready to put the request on the wire.
      final next = build();
      if (previousRequest != null &&
          (previousRequest.uri != next.uri ||
              previousRequest.method != next.method)) {
        throw const SipFailure(SipError.stopped);
      }
      previousRequest = next;
      final packet = Packet(next.start, [
        ...next.headers,
        ...signatures,
      ], next.body);
      final key = _key(packet);
      final pending = _Pending(packet, onProgress, ringingTimeout);
      if (_pending.containsKey(key)) {
        throw const SipFailure(SipError.invalidState);
      }
      _pending[key] = pending;
      final Packet response;
      try {
        pending.arm(deadline ?? timeout);
        onSend?.call(packet);
        send(packet);
        response = await pending.result.future;
      } finally {
        pending.timer?.cancel();
        _pending.remove(key);
        if (onLateSuccess != null) {
          // Keep the transaction identity for late ACKs without retaining
          // SDP or Authorization in the cache.
          final identity = Packet(packet.start, [
            for (final h in packet.headers)
              if (const {
                'Via',
                'From',
                'To',
                'Route',
                'Call-ID',
                'CSeq',
              }.contains(h.$1))
                h,
          ]);
          _remember(_retiredInvites, key, (identity, onLateSuccess));
        }
      }
      final code = response.code!;
      final challenge = code == 401 || code == 407;
      if (!authenticate || !challenge || !(allowRetry?.call() ?? true)) {
        return response;
      }
      final previous = challenges[code];
      if (previous != null &&
          (!refreshed.add(code) || !_digest.isFreshStale(previous, response))) {
        throw SipFailure(
          SipError.authentication,
          status: code,
          authenticationIssue: AuthenticationIssue.rejectedResponse,
        );
      }
      challenges[code] = response;
    }
  }

  /// ACKs for non-2xx and CANCEL use the INVITE transaction's Via.
  Packet sameTransaction(Packet invite, String method, {String? to}) => build(
    method: method,
    uri: invite.uri!,
    id: invite.id,
    seq: invite.seq,
    via: invite.require('Via'),
    from: invite.require('From'),
    to: to ?? invite.require('To'),
    extra: [for (final v in invite.all('Route')) ('Route', v)],
  );

  void acknowledge(Packet response, Packet ack) {
    _remember(_acks, (_key(response), response.toTag), ack);
    send(ack);
  }

  void reply(
    Packet request,
    int code, {
    String? localTag,
    List<Header> extra = const [],
    String body = '',
  }) {
    final response = request.reply(
      code,
      localTag: localTag,
      extra: extra,
      body: body,
    );
    _remember(_replies, _key(request), response);
    send(response);
  }

  void _remember<K extends Object, V>(Map<K, V> cache, K key, V response) {
    if (_closed) return;
    if (cache.length >= 128 && !cache.containsKey(key)) {
      final oldest = cache.keys.first;
      cache.remove(oldest);
      _expiries.remove((cache, oldest))?.cancel();
    }
    cache[key] = response;
    final entry = (cache, key);
    _expiries.remove(entry)?.cancel();
    _expiries[entry] = Timer(const Duration(seconds: 32), () {
      cache.remove(key);
      _expiries.remove(entry);
    });
  }

  void send(Packet packet) => _write(packet.encode());

  void _write(String data) {
    if (_closed) return;
    try {
      _transport.send(data);
    } catch (_) {
      _lost();
    }
  }

  void _receive(String data) {
    if (_closed || data == '\r\n') return;
    if (data == '\r\n\r\n') {
      _write('\r\n');
      return;
    }
    try {
      final packet = Packet.parse(data);
      final key = _key(packet);
      final code = packet.code;
      if (code == null) {
        final cached = _replies[key];
        if (cached != null) {
          send(cached);
          return;
        }
        onRequest(packet);
        return;
      }
      if (packet.method == 'INVITE' && code >= 200) {
        final ack = _acks[(key, packet.toTag)];
        if (ack != null && packet.fromTag == ack.fromTag) {
          send(ack);
          return;
        }
      }
      final tx = _pending[key];
      if (tx == null && code >= 200 && packet.method == 'INVITE') {
        final lateResponse = _retiredInvites[key];
        if (lateResponse != null && lateResponse.$1.fromTag == packet.fromTag) {
          if (code < 300) {
            lateResponse.$2(packet);
          } else {
            acknowledge(
              packet,
              sameTransaction(lateResponse.$1, 'ACK', to: packet.require('To')),
            );
          }
        }
        return;
      }
      if (tx == null ||
          tx.result.isCompleted ||
          packet.fromTag != tx.packet.fromTag ||
          (tx.packet.toTag != null && tx.packet.toTag != packet.toTag)) {
        return;
      }
      if (code < 200) {
        tx.progress(packet);
        return;
      }
      if (packet.method == 'INVITE' && code >= 300) {
        acknowledge(
          packet,
          sameTransaction(tx.packet, 'ACK', to: packet.require('To')),
        );
      }
      tx.result.complete(packet);
    } on SipFailure {
      // Ignore malformed/unrelated frames. A real request still has a deadline.
    } on FormatException {
      // Ignore malformed text without forwarding any payload to application logs.
    }
  }

  void _lost() {
    if (_closed) return;
    unawaited(close(const SipFailure(SipError.transport)));
    onLost();
  }

  Future<void> close([
    SipFailure error = const SipFailure(SipError.stopped),
  ]) async {
    if (_closed) return;
    _closed = true;
    _keepAlive?.cancel();
    for (final timer in _expiries.values) {
      timer.cancel();
    }
    _expiries.clear();
    _acks.clear();
    _retiredInvites.clear();
    _replies.clear();
    for (final tx in _pending.values) {
      tx.timer?.cancel();
      if (!tx.result.isCompleted) tx.result.completeError(error);
    }
    _pending.clear();
    try {
      await _subscription?.cancel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _transport.close().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}

final class _Pending {
  _Pending(this.packet, this.onProgress, this.ringingTimeout);
  final Packet packet;
  final void Function(Packet)? onProgress;
  final Duration? ringingTimeout;
  final result = Completer<Packet>();
  Timer? timer;
  bool _extended = false;

  void arm(Duration delay) {
    timer?.cancel();
    timer = Timer(delay, () {
      if (!result.isCompleted) {
        result.completeError(const SipFailure(SipError.timeout));
      }
    });
  }

  void progress(Packet response) {
    if (!_extended && ringingTimeout != null) {
      _extended = true;
      arm(ringingTimeout!);
    }
    onProgress?.call(response);
  }
}
