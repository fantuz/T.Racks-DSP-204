/// Returns the length-addressed footer position for a complete DSP frame.
/// Payload data may itself contain `10 03`, so scanning for that byte pair is
/// not safe.
int? protocolFooterIndex(List<int> frame) {
  if (frame.length < 8 || frame[0] != 0x10 || frame[1] != 0x02) return null;
  final footerIndex = 5 + frame[4];
  if (frame.length < footerIndex + 3 ||
      frame[footerIndex] != 0x10 ||
      frame[footerIndex + 1] != 0x03) {
    return null;
  }
  return footerIndex;
}

bool protocolChecksumIsValid(List<int> frame) {
  final footerIndex = protocolFooterIndex(frame);
  if (footerIndex == null || frame.length != footerIndex + 3) return false;

  var checksum = 1;
  for (var i = 2; i < footerIndex; i++) {
    checksum ^= frame[i];
  }
  return frame[footerIndex + 2] == checksum;
}

/// Response opcode used by the firmware for a request opcode.
///
/// Reads normally echo their opcode, configuration reads return 0x24, and
/// ping plus state-changing commands return the generic 0x01 acknowledgement.
int expectedResponseCommand(int requestCommand) => switch (requestCommand) {
  0x10 || 0x13 || 0x14 || 0x22 || 0x29 || 0x2c || 0x40 => requestCommand,
  0x27 => 0x24,
  _ => 0x01,
};

bool protocolResponseMatches(int expectedCommand, List<int> response) =>
    _responseEnvelopeIsValid(response) &&
    response[5] == expectedCommand &&
    _responseShapeIsValid(expectedCommand, response);

bool _responseEnvelopeIsValid(List<int> response) =>
    response.length > 5 &&
    response[2] == 0x01 &&
    response[3] == 0x00 &&
    protocolChecksumIsValid(response);

bool _responseShapeIsValid(int command, List<int> response) {
  final payloadLength = response[4];
  return switch (command) {
    0x01 || 0x10 => payloadLength == 1,
    0x13 => payloadLength >= 2,
    0x14 => payloadLength == 2,
    0x22 => payloadLength == 21,
    // Config reply: command + echoed page + at least one data byte. A bare
    // command/page frame is truncated and must not advance synchronization.
    0x24 => payloadLength >= 3,
    // Preset-name responses are slot byte plus a fixed 14-byte name.
    0x29 => payloadLength == 16,
    0x2c => payloadLength == 7,
    0x40 => payloadLength == 39,
    _ => false,
  };
}

/// Correlates one response to the exact request that opened its window.
///
/// Opcode-only matching is insufficient for config pages and preset slots,
/// and accepting malformed response shapes can advance startup on footer or
/// status bytes. The decoder has already checked framing/checksum; this class
/// deliberately repeats checksum validation for direct callers.
class ProtocolResponseMatcher {
  ProtocolResponseMatcher.forRequest(List<int> request)
    : requestCommand = request.length > 5 ? request[5] : -1,
      expectedCommand = request.length > 5
          ? expectedResponseCommand(request[5])
          : -1,
      discriminator = request.length > 6 &&
              (request[5] == 0x27 || request[5] == 0x29)
          ? request[6]
          : null;

  final int requestCommand;
  final int expectedCommand;
  final int? discriminator;

  bool get expectsGenericAck => expectedCommand == 0x01;

  bool matches(List<int> response) {
    if (!_responseEnvelopeIsValid(response) ||
        response[5] != expectedCommand ||
        !_responseShapeIsValid(expectedCommand, response)) {
      return false;
    }
    if (expectedCommand == 0x24 || expectedCommand == 0x29) {
      return discriminator != null && response[6] == discriminator;
    }
    return true;
  }
}

/// Reassembles the DSP byte stream into complete protocol frames.
///
/// TCP does not preserve application message boundaries: one callback may
/// contain a fragment or several frames. The protocol's one-byte payload
/// length makes framing deterministic (`total length = payload + 8`).
class ProtocolFrameDecoder {
  final List<int> _buffer = [];

  List<List<int>> add(List<int> bytes) {
    _buffer.addAll(bytes);
    final frames = <List<int>>[];

    while (true) {
      final start = _findStart();
      if (start < 0) {
        // Retain a possible first header byte across callbacks.
        final keepHeaderPrefix = _buffer.isNotEmpty && _buffer.last == 0x10;
        final last = keepHeaderPrefix ? 0x10 : null;
        _buffer.clear();
        if (last != null) _buffer.add(last);
        break;
      }
      if (start > 0) _buffer.removeRange(0, start);
      if (_buffer.length < 5) break;

      final payloadLength = _buffer[4];
      final frameLength = payloadLength + 8;
      // Never scan inside an incomplete declared frame. Its payload may
      // legitimately contain a complete checksum-valid frame-shaped byte
      // sequence. Transport timeout/disconnect is the explicit recovery
      // boundary for a false incomplete header.
      if (_buffer.length < frameLength) break;

      final candidate = _buffer.sublist(0, frameLength);
      if (!protocolChecksumIsValid(candidate)) {
        // Invalid footer or checksum: discard only the first byte and
        // resynchronise. A corrupt frame must never reach state or meter
        // consumers merely because its declared length and footer look valid.
        _buffer.removeAt(0);
        continue;
      }

      frames.add(List<int>.unmodifiable(candidate));
      _buffer.removeRange(0, frameLength);
    }

    return frames;
  }

  void reset() => _buffer.clear();

  int _findStart() {
    for (var i = 0; i < _buffer.length - 1; i++) {
      if (_buffer[i] == 0x10 && _buffer[i + 1] == 0x02) return i;
    }
    return -1;
  }
}
