import 'dart:async';

import 'package:sip_calling/sip_calling.dart';
import 'package:sip_calling/src/wire.dart';

const offer = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 8\r\na=sendrecv\r\n';
const answer = 'v=0\r\nm=audio 9 RTP/SAVPF 8\r\na=sendrecv\r\n';
const testDomain = 'reg.example.test:5060';
const remoteContact = '<sip:peer@edge.example.test:443;transport=ws>';
const authChallenge = 'Digest realm="voice.example.test", nonce="test-nonce"';

SipAccount account({String? realm = 'voice.example.test', String? url}) =>
    SipAccount(
      webSocketUrl: url ?? 'wss://edge.example.test/',
      addressOfRecord: 'sip:007@$testDomain',
      password: 'fake-password',
      realm: realm,
      expires: 60,
    );

Future<void> settle() => Future<void>.delayed(Duration.zero);

class Phone implements AudioSession {
  Phone(this.signal);
  final AudioListener signal;
  bool autoConnect = true;
  @override
  Future<void> resumePlayback() async => signal(AudioSignal.playbackResumed);
  bool muted = false, closed = false, rejectSdp = false;
  int rollbacks = 0;
  bool? held;
  String? applied;
  Completer<void>? gate;

  Completer<void>? closeGate;
  @override
  Future<void> close() async {
    await closeGate?.future;
    closed = true;
  }

  @override
  Future<String> createOffer({required bool held}) async {
    this.held = held;
    await gate?.future;
    return held ? offer.replaceFirst('sendrecv', 'inactive') : offer;
  }

  @override
  Future<void> applyAnswer(String sdp) async {
    if (rejectSdp) throw StateError('untrusted SDP');
    applied = sdp;
    if (autoConnect) signal(AudioSignal.connected);
  }

  @override
  Future<String> createAnswer(
    String sdp, {
    required bool held,
    bool Function()? cancelled,
  }) async {
    await gate?.future;
    if (cancelled?.call() == true) throw const SipFailure(SipError.stopped);
    if (autoConnect) signal(AudioSignal.connected);
    if (rejectSdp) throw StateError('untrusted SDP');
    this.held = held;
    applied = sdp;
    return held ? answer.replaceFirst('sendrecv', 'inactive') : answer;
  }

  @override
  Future<void> rollback() async {
    rollbacks++;
  }

  @override
  Future<void> setMuted(bool muted) async {
    this.muted = muted;
  }
}

class Lab implements SipTransport {
  Lab({
    bool autoRegister = true,
    this.reject = false,
    Duration timeout = const Duration(seconds: 3),
    int maxCalls = 2,
  }) {
    client = CallingClient(
      audio: makePhone,
      timeout: timeout,
      connector: (uri) async {
        endpoint = uri;
        return this;
      },
      maxCalls: maxCalls,
      keepAlive: Duration.zero,
    );
    client.events.listen(events.add);
    if (autoRegister) onRegister = (p) => reply(p, 200);
  }

  late final CallingClient client;
  final events = <CallingEvent>[];
  final phones = <Phone>[];
  final sent = <Packet>[];
  final received = StreamController<String>();
  final bool reject;
  Uri? endpoint;
  void Function(Packet)? onRegister;
  void Function(Packet)? onPacket;
  bool closed = false;
  Completer<void>? gate;
  Phone makePhone(AudioListener onFailure) {
    final phone = Phone(onFailure)
      ..gate = gate
      ..rejectSdp = reject;
    phones.add(phone);
    return phone;
  }

  @override
  Stream<String> get messages => received.stream;
  @override
  void send(String raw) {
    if (raw == '\r\n' || raw == '\r\n\r\n') return;
    final packet = Packet.parse(raw);
    sent.add(packet);
    if (packet.method == 'REGISTER') onRegister?.call(packet);
    onPacket?.call(packet);
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!received.isClosed) await received.close();
  }

  void inject(Packet p) => received.add(p.encode());
  void reply(
    Packet request,
    int code, {
    String body = '',
    List<Header> extra = const [],
  }) {
    inject(
      request.reply(
        code,
        localTag: 'server',
        extra: [
          if (request.method == 'INVITE' && code == 200)
            ('Contact', remoteContact),
          if (body.isNotEmpty) ('Content-Type', 'application/sdp'),
          ...extra,
        ],
        body: body,
      ),
    );
  }

  Packet incoming(
    String method, {
    String id = 'incoming',
    String? tag,
    int seq = 1,
    String? branch,
    String body = '',
    List<Header> extra = const [],
  }) {
    final request = Packet('$method sip:007@$testDomain SIP/2.0', [
      ('Via', 'SIP/2.0/WSS pbx.invalid;branch=${branch ?? 'z9hG4bK-$id-$seq'}'),
      ('From', '"Caller" <sip:202@$testDomain>;tag=server'),
      ('To', '<sip:007@$testDomain>${tag == null ? '' : ';tag=$tag'}'),
      ('Call-ID', id),
      ('CSeq', '$seq $method'),
      ('Contact', remoteContact),
      if (body.isNotEmpty &&
          !extra.any((header) => header.$1 == 'Content-Type'))
        ('Content-Type', 'application/sdp'),
      ...extra,
    ], body);
    inject(request);
    return request;
  }

  Future<String> dial([String number = '202']) async {
    final id = client.dial(number);
    await settle();
    reply(sent.last, 200, body: answer);
    await settle();
    return id;
  }

  Future<void> register() => client.register(account());
  Future<void> dispose() => client.dispose();
}
