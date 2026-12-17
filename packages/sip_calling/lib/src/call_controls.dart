part of 'call_leg.dart';

extension CallControls on CallLeg {
  void _active() {
    if (!isTalking || _media == null) {
      throw const SipFailure(SipError.invalidState);
    }
  }

  Future<void> setMuted(bool muted) async {
    final session = _media;
    if (session == null || _ended || _phase == CallPhase.terminating) {
      throw const SipFailure(SipError.invalidState);
    }
    if (!muted && (_offerPending || _muting)) {
      throw const SipFailure(SipError.busy);
    }
    if (_muted == muted && !_muting) return;
    _muting = true;
    _muted = muted;
    try {
      await session.setMuted(muted || _held).timeout(_link.timeout);
      if (_ended) return;
      if (_muted != muted) {
        await session.setMuted(_muted || _held).timeout(_link.timeout);
      }
      _emit(_phase);
    } catch (_) {
      if (!_ended) _mediaLost();
      throw const SipFailure(SipError.media);
    } finally {
      _muting = false;
    }
  }

  Future<void> setHeld(bool held) async {
    _active();
    if (_offerPending || _muting) throw const SipFailure(SipError.busy);
    if (_held == held) return;
    if (!held && !canSpeak()) throw const SipFailure(SipError.busy);
    _offerPending = true;
    final session = _media!;
    var pending = false, answered = false;
    try {
      if (held) await session.setMuted(true).timeout(_link.timeout);
      final sdp = await session.createOffer(held: held).timeout(_link.timeout);
      pending = true;
      _active();
      final response = await _link.request(
        () => dialog.request(
          'INVITE',
          extra: const [('Content-Type', 'application/sdp')],
          body: sdp,
        ),
        allowRetry: () => isTalking,
      );
      _success(response);
      answered = true;
      _updateTarget(response);
      dialog.ack(response);
      _active();
      if (!hasAudio(response)) throw const SipFailure(SipError.media);
      await session.applyAnswer(response.body).timeout(_link.timeout);
      await session.setMuted(_muted || held).timeout(_link.timeout);
      _active();
      _remoteHeld = _remoteHold(response.body);
      _held = held;
      _emit(_phase);
    } catch (error) {
      if (isTalking) {
        try {
          if (answered || !pending) throw const SipFailure(SipError.media);
          await session.rollback().timeout(_link.timeout);
          await session.setMuted(_muted || _held).timeout(_link.timeout);
        } catch (_) {
          await _terminate(EndReason.mediaFailure);
        }
      }
      if (error is SipFailure) rethrow;
      throw const SipFailure(SipError.media);
    } finally {
      _offerPending = false;
    }
  }

  void _updateTarget(Packet message) {
    final contact = message.first('Contact');
    if (contact != null) dialog.remoteTarget = addressUri(contact);
  }

  Future<void> _answerUpdate(Packet invite) async {
    if (!isTalking || _offerPending || _muting) {
      _link.reply(invite, 491);
      return;
    }
    if (!hasAudio(invite)) {
      _link.reply(invite, 488);
      return;
    }
    _offerPending = true;
    _incomingUpdate = invite;
    _link.reply(invite, 100);
    try {
      final sdp = await _media!
          .createAnswer(
            invite.body,
            held: _held,
            cancelled: () => _incomingUpdate != invite || !isTalking,
          )
          .timeout(_link.timeout);
      if (!isTalking) return;
      // A late successful media commit cannot be represented by the rejected
      // re-INVITE. Never silently keep a mismatched microphone direction.
      if (_incomingUpdate != invite) throw const SipFailure(SipError.media);
      _updateTarget(invite);
      _remoteHeld = _remoteHold(invite.body);
      _link.reply(
        invite,
        200,
        extra: [
          ('Contact', _link.contact),
          ('Content-Type', 'application/sdp'),
        ],
        body: sdp,
      );
      _emit(_phase);
    } catch (error) {
      if (_incomingUpdate != invite &&
          error is SipFailure &&
          error.kind == SipError.stopped) {
        return;
      }
      if (isTalking) {
        if (_incomingUpdate == invite) _link.reply(invite, 488);
        await _terminate(EndReason.mediaFailure);
      }
    } finally {
      _incomingUpdate = null;
      _offerPending = false;
    }
  }

  Future<void> sendDtmf(String tone) async {
    _active();
    if (!RegExp(r'^[0-9*#A-D]$').hasMatch(tone)) {
      throw ArgumentError('Expected a single DTMF tone.');
    }
    if (_held || _offerPending) throw const SipFailure(SipError.invalidState);
    final result = await _link.request(
      () => dialog.request(
        'INFO',
        extra: const [('Content-Type', 'application/dtmf-relay')],
        body: 'Signal=$tone\r\nDuration=160\r\n',
      ),
      allowRetry: () => isTalking,
    );
    _success(result);
  }

  Future<void> transfer(String target) async {
    _active();
    if (_transfer == TransferPhase.pending || _offerPending) {
      throw const SipFailure(SipError.busy);
    }
    _transfer = TransferPhase.pending;
    _emit(_phase);
    try {
      final result = await _link.request(
        () => dialog.request(
          'REFER',
          extra: [
            ('Refer-To', '<$target>'),
            ('Referred-By', '<${_link.account.addressOfRecord}>'),
          ],
        ),
        onSend: (request) {
          _referSeq = request.seq;
        },
        allowRetry: () => isTalking,
      );
      _success(result);
      if (_transfer != TransferPhase.pending) return;
      _transferTimer = Timer(
        ringingTimeout,
        () => _completeTransfer(false, 408),
      );
    } on SipFailure catch (error) {
      _completeTransfer(false, error.status);
      rethrow;
    }
  }

  void _notifyTransfer(Packet packet) {
    final event = packet.first('Event') ?? '';
    final id = parameter(event, 'id');
    if (_transfer != TransferPhase.pending ||
        event.split(';').first.trim().toLowerCase() != 'refer' ||
        (id != null && id != '$_referSeq')) {
      _link.reply(packet, 481);
      return;
    }
    final content = packet
        .first('Content-Type')
        ?.split(';')
        .first
        .trim()
        .toLowerCase();
    final status = RegExp(
      r'^SIP/2\.0 ([1-6]\d\d)\b',
    ).firstMatch(packet.body)?[1];
    if (content != 'message/sipfrag' || status == null) {
      _link.reply(packet, 400);
      return;
    }
    _link.reply(packet, 200);
    final code = int.parse(status);
    if (code >= 200) {
      _completeTransfer(code < 300, code);
    } else if (packet
            .first('Subscription-State')
            ?.toLowerCase()
            .startsWith('terminated') ==
        true) {
      _completeTransfer(false, code);
    }
  }

  void stopTransfer() => _completeTransfer(false, null);

  void _completeTransfer(bool success, int? status) {
    if (_transfer != TransferPhase.pending) return;
    _transferTimer?.cancel();
    _transfer = success ? TransferPhase.succeeded : TransferPhase.failed;
    onTransfer(TransferResult(handle, success, status));
    _emit(_phase, status: status);
  }
}

void _success(Packet response) {
  if (response.code! >= 300) {
    throw SipFailure(SipError.rejected, status: response.code);
  }
}
