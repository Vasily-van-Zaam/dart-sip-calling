/// One SIP identity. The WebSocket endpoint, registrar and authentication
/// realm can all be different. [password] is the SIP password.
final class SipAccount {
  SipAccount({
    required String webSocketUrl,
    required this.addressOfRecord,
    required this.password,
    String? authorizationUser,
    this.realm,
    this.expires = 300,
  }) : endpoint = _parseEndpoint(webSocketUrl) {
    final local = const {
      '127.0.0.1',
      '::1',
      'localhost',
    }.contains(endpoint.host);
    if ((!local && endpoint.scheme != 'wss') ||
        !const {'ws', 'wss'}.contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasFragment ||
        endpoint.hasQuery ||
        (endpoint.hasPort && endpoint.port < 1) ||
        endpoint.port > 65535) {
      throw ArgumentError('Use wss://host/path or a loopback ws:// address.');
    }
    final match = _address.firstMatch(addressOfRecord);
    if (match == null ||
        !_validHost(match[2]!) ||
        !_validPort(match[3]) ||
        addressOfRecord.length > 512) {
      throw ArgumentError('Expected sip:user@host with an optional port.');
    }
    user = match[1]!;
    authority = addressOfRecord.substring(4 + user.length + 1);
    this.authorizationUser = authorizationUser ?? user;
    if (password.isEmpty ||
        expires < 1 ||
        expires > 86400 ||
        !_safe(this.authorizationUser) ||
        this.authorizationUser.contains(':') ||
        (realm != null && !_safe(realm!))) {
      throw ArgumentError('Invalid credentials, realm or registration expiry.');
    }
  }

  // Uri normalizes an explicit port 0 away for WebSocket schemes.
  static Uri _parseEndpoint(String value) {
    final raw = RegExp(
      r'^wss?://([^/?#\\\s]+)(/[^\s?#\\]*)?$',
    ).firstMatch(value);
    if (raw == null ||
        raw[1]!.contains('@') ||
        RegExp(r':0*$').hasMatch(raw[1]!)) {
      throw ArgumentError('Invalid WebSocket address.');
    }
    final uri = Uri.tryParse(value);
    if (uri == null) throw ArgumentError('Invalid WebSocket address.');
    return uri;
  }

  final Uri endpoint;
  final String addressOfRecord;
  final String password;
  final String? realm;
  final int expires;
  late final String user;
  late final String authority;
  late final String authorizationUser;

  String get registrar => 'sip:$authority';

  /// Accepts an extension, an international number or a local service code.
  /// The app is responsible for allowing the destination before dialing.
  String target(String number) {
    if (!RegExp(r'^\+?[0-9*#]{1,64}$').hasMatch(number)) {
      throw ArgumentError('Use digits, *, # and an optional leading +.');
    }
    return 'sip:${number.replaceAll('#', '%23')}@$authority';
  }

  static final _address = RegExp(
    r'^sip:([a-zA-Z0-9_+.*!~%-]+)@([a-zA-Z0-9.-]+|\[[0-9A-Fa-f:]+\])(?::([0-9]{1,5}))?$',
  );

  static bool _validHost(String host) {
    if (host.startsWith('[')) {
      try {
        Uri.parseIPv6Address(host.substring(1, host.length - 1));
        return true;
      } on FormatException {
        return false;
      }
    }
    return host.length <= 253 &&
        host
            .split('.')
            .every(
              (part) =>
                  part.isNotEmpty &&
                  part.length <= 63 &&
                  !part.startsWith('-') &&
                  !part.endsWith('-'),
            );
  }

  static bool _validPort(String? port) =>
      port == null || (int.parse(port) > 0 && int.parse(port) <= 65535);

  static bool _safe(String value) =>
      value.trim().isNotEmpty &&
      value.length <= 256 &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

  @override
  String toString() => 'SipAccount(redacted)';
}
