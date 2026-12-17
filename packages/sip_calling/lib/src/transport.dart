import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'model.dart';

typedef SipConnector = Future<SipTransport> Function(Uri endpoint);

/// Each message carries one complete SIP packet (RFC 7118).
abstract interface class SipTransport {
  Stream<String> get messages;
  void send(String packet);
  Future<void> close();
}

final class WebSocketSipTransport implements SipTransport {
  WebSocketSipTransport._(this._socket);
  final WebSocketChannel _socket;

  static Future<SipTransport> connect(Uri endpoint) async {
    final socket = WebSocketChannel.connect(endpoint, protocols: const ['sip']);
    try {
      await socket.ready;
      if (socket.protocol != 'sip') {
        throw const SipFailure(SipError.protocol);
      }
      return WebSocketSipTransport._(socket);
    } catch (_) {
      // The channel reports a failed handshake both on ready and the stream.
      unawaited(socket.stream.drain<void>().catchError((Object _) {}));
      unawaited(socket.sink.close().catchError((Object _) {}));
      rethrow;
    }
  }

  @override
  Stream<String> get messages => _socket.stream.map((dynamic data) {
    if (data is String) return data;
    if (data is List<int>) return utf8.decode(data);
    throw const SipFailure(SipError.protocol);
  });

  @override
  void send(String packet) => _socket.sink.add(packet);

  @override
  Future<void> close() async {
    await _socket.sink.close(1000);
  }
}
