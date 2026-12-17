import 'dart:async';

import 'package:sip_calling/sip_calling.dart';

/// A custom media adapter can live in another package. Registration alone
/// must neither start recording nor require a microphone.
Future<void> main() async {
  final client = CallingClient(
    audio: (_) => throw StateError('Attach media before dialing.'),
  );
  final updates = client.events.listen((event) {
    if (event is Registration) {
      assert(!event.isRegistered);
    }
  });
  assert(client.calls.isEmpty);
  await updates.cancel();
  await client.dispose();
}
