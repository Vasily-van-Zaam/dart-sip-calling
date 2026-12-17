import 'package:sip_calling/sip_calling.dart';

/// Negotiate a single protected audio stream. Check the incoming offer before
/// requesting a microphone. No SDES keys or cleartext RTP fallback.
void validateAudioSdp(String sdp) {
  final lines = sdp.split(RegExp(r'\r?\n'));
  final media = lines.where((line) => line.startsWith('m='));
  if (lines.first != 'v=0' ||
      media.length != 1 ||
      !RegExp(
        r'^m=audio [1-9]\d* (?:UDP/TLS/RTP/SAVPF|TCP/DTLS/RTP/SAVPF|RTP/SAVPF) \d',
      ).hasMatch(media.first) ||
      !lines.any(
        (l) => RegExp(
          r'^a=fingerprint:sha-(?:256|384|512) [a-fA-F0-9:]+$',
          caseSensitive: false,
        ).hasMatch(l),
      ) ||
      !lines.any((l) => l.startsWith('a=ice-ufrag:') && l.length > 12) ||
      !lines.any((l) => l.startsWith('a=ice-pwd:') && l.length > 10) ||
      !lines.contains('a=rtcp-mux') ||
      lines.any((l) => l.startsWith('a=crypto:'))) {
    throw const SipFailure(SipError.media);
  }
}
