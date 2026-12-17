import 'link.dart';
import 'wire.dart';

/// Identifies a dialog by both tags, independently of transaction branches.
/// The route set is frozen on establishment. Only a target refresh changes
/// the remote Contact.
final class Dialog {
  Dialog.outbound(this.link, String target)
    : _seq = 0,
      id = token(16),
      localTag = token(8),
      local = '<${link.account.addressOfRecord}>',
      remote = '<$target>',
      remoteTarget = target;

  Dialog.inbound(this.link, Packet offer)
    : _seq = 0,
      id = offer.id,
      localTag = token(8),
      local = offer.require('To'),
      remote = offer.require('From'),
      remoteTarget = addressUri(offer.require('Contact')),
      remoteSeq = offer.seq,
      routes = offer.all('Record-Route').expand(splitList).toList() {
    _validateRoutes();
    if (offer.fromTag == null) malformed();
  }

  Dialog._fork(Dialog source, Packet response)
    : link = source.link,
      id = source.id,
      localTag = source.localTag,
      local = source.local,
      remote = response.require('To'),
      remoteTarget = source.remoteTarget,
      _seq = response.seq {
    establish(response);
  }

  /// A late 2xx establishes a separate dialog even after cancellation. It
  /// requires its own ACK and BYE, never a new call or microphone capture.
  void dismissFork(Packet response) {
    final fork = Dialog._fork(this, response);
    fork.ack(response);
    link.send(fork.request('BYE'));
  }

  final SipLink link;
  final String id;
  final String localTag;
  final String local;
  String remote;
  String remoteTarget;
  int remoteSeq = -1;
  int _seq;
  List<String> routes = const [];

  String get from => '$local;tag=$localTag';
  String? get remoteTag => tag(remote);
  String get replaces => '$id;to-tag=$remoteTag;from-tag=$localTag';

  bool matches(Packet p) =>
      p.id == id && p.toTag == localTag && p.fromTag == remoteTag;

  void establish(Packet ok) {
    if (ok.toTag == null) malformed();
    final target = addressUri(ok.require('Contact'));
    remote = ok.require('To');
    remoteTarget = target;
    routes = ok
        .all('Record-Route')
        .expand(splitList)
        .toList()
        .reversed
        .toList();
    _validateRoutes();
  }

  void _validateRoutes() {
    for (final route in routes) {
      addressUri(route);
    }
  }

  Packet request(
    String method, {
    List<Header> extra = const [],
    String body = '',
    int? ackSeq,
  }) {
    final strict =
        routes.isNotEmpty &&
        !RegExp(
          r';lr(?:[;=>?]|$)',
          caseSensitive: false,
        ).hasMatch(addressUri(routes.first));
    return link.build(
      method: method,
      uri: strict ? addressUri(routes.first) : remoteTarget,
      id: id,
      seq: ackSeq ?? ++_seq,
      from: from,
      to: remote,
      extra: [
        for (final route in routes.skip(strict ? 1 : 0)) ('Route', route),
        if (strict) ('Route', '<$remoteTarget>'),
        if (method == 'INVITE' || method == 'REFER') ('Contact', link.contact),
        if (method == 'INVITE') ('Allow', allowed),
        ...extra,
      ],
      body: body,
    );
  }

  void ack(Packet response) =>
      link.acknowledge(response, request('ACK', ackSeq: response.seq));
}
