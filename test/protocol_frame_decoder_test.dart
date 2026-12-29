import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/protocol.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';

List<int> _response(
  int command, [
  List<int> payload = const [],
  int source = 0x01,
  int destination = 0x00,
]) {
  final body = [source, destination, payload.length + 1, command, ...payload];
  var checksum = 1;
  for (final byte in body) {
    checksum ^= byte;
  }
  return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
}

void main() {
  test('reassembles a frame split across callbacks', () {
    final decoder = ProtocolFrameDecoder();
    final frame = TRacks204Protocol.deviceInfo();

    expect(decoder.add(frame.sublist(0, 4)), isEmpty);
    expect(decoder.add(frame.sublist(4)), [frame]);
  });

  test('emits every coalesced frame in order', () {
    final decoder = ProtocolFrameDecoder();
    final first = TRacks204Protocol.ping();
    final second = TRacks204Protocol.activePreset();

    expect(decoder.add([...first, ...second]), [first, second]);
  });

  test('resynchronises after unrelated or malformed bytes', () {
    final decoder = ProtocolFrameDecoder();
    final frame = TRacks204Protocol.runtimeStatus();

    expect(decoder.add([0x99, 0x10, 0x02, 0, 1, 1, 0, 0, 0, ...frame]), [frame]);
  });

  test('retains a split header prefix', () {
    final decoder = ProtocolFrameDecoder();
    final frame = TRacks204Protocol.meters();

    expect(decoder.add([0xaa, 0x10]), isEmpty);
    expect(decoder.add(frame.sublist(1)), [frame]);
  });

  test('uses the declared length when payload contains a footer byte pair', () {
    final decoder = ProtocolFrameDecoder();
    final body = [0x01, 0x00, 0x04, 0x24, 0x00, 0x10, 0x03];
    var checksum = 1;
    for (final byte in body) {
      checksum ^= byte;
    }
    final frame = [0x10, 0x02, ...body, 0x10, 0x03, checksum];

    expect(protocolFooterIndex(frame), 9);
    expect(decoder.add(frame), [frame]);
  });

  test('drops a checksum-invalid frame and resynchronises to the next one', () {
    final decoder = ProtocolFrameDecoder();
    final corrupt = [...TRacks204Protocol.runtimeStatus()];
    corrupt[corrupt.length - 1] ^= 0xff;
    final valid = TRacks204Protocol.meters();

    expect(decoder.add([...corrupt, ...valid]), [valid]);
  });

  test('recovers an incomplete false header only at explicit reset', () {
    final decoder = ProtocolFrameDecoder();
    final valid = TRacks204Protocol.deviceInfo();
    final falseHeader = [0x10, 0x02, 0x00, 0x01, 0xff, 0x99, 0x98];

    expect(decoder.add([...falseHeader, ...valid]), isEmpty);
    decoder.reset();
    expect(decoder.add(valid), [valid]);
  });

  test(
    'preserves a nested valid-looking frame inside a fragmented payload',
    () {
      final decoder = ProtocolFrameDecoder();
      final nested = TRacks204Protocol.deviceInfo();
      final payload = [0x24, ...nested, 0x55];
      final body = [0x01, 0x00, payload.length, ...payload];
      var checksum = 1;
      for (final byte in body) {
        checksum ^= byte;
      }
      final outer = [0x10, 0x02, ...body, 0x10, 0x03, checksum];
      final splitAfterNested = 6 + nested.length;

      expect(decoder.add(outer.sublist(0, splitAfterNested)), isEmpty);
      expect(decoder.add(outer.sublist(splitAfterNested)), [outer]);
    },
  );

  test('matches only the expected response opcode', () {
    expect(expectedResponseCommand(0x12), 0x01);
    expect(expectedResponseCommand(0x20), 0x01);
    expect(expectedResponseCommand(0x21), 0x01);
    expect(expectedResponseCommand(0x26), 0x01);
    expect(expectedResponseCommand(0x27), 0x24);
    expect(expectedResponseCommand(0x34), 0x01);
    expect(protocolResponseMatches(0x01, _response(0x40)), isFalse);
    expect(protocolResponseMatches(0x01, _response(0x01)), isTrue);
    final corruptAck = _response(0x01);
    corruptAck[8] ^= 0xff;
    expect(protocolResponseMatches(0x01, corruptAck), isFalse);
  });

  test('request matcher rejects wrong endpoint, page and preset slot', () {
    final deviceInfo = ProtocolResponseMatcher.forRequest(
      TRacks204Protocol.deviceInfo(),
    );
    expect(
      deviceInfo.matches(_response(0x13, 'DSP204'.codeUnits, 0x00, 0x00)),
      isFalse,
    );
    expect(
      deviceInfo.matches(_response(0x13, 'DSP204'.codeUnits, 0x01, 0x01)),
      isFalse,
    );

    final page = ProtocolResponseMatcher.forRequest(
      TRacks204Protocol.configPage(4),
    );
    expect(page.matches(_response(0x24, [3, 0xaa])), isFalse);
    expect(page.matches(_response(0x24, [4, 0xaa])), isTrue);

    final preset = ProtocolResponseMatcher.forRequest(
      TRacksProto.loadAllPresetsCommands[7],
    );
    expect(
      preset.matches(
        _response(0x29, [6, ...'U07'.padRight(14).codeUnits]),
      ),
      isFalse,
    );
    expect(
      preset.matches(
        _response(0x29, [7, ...'U08'.padRight(14).codeUnits]),
      ),
      isTrue,
    );
  });

  test('request matcher rejects truncated fixed-shape read responses', () {
    final cases = <(List<int>, List<int>)>[
      (TRacks204Protocol.activePreset(), _response(0x14)),
      (TRacks204Protocol.presetOccupancy(), _response(0x22, [0])),
      (TRacks204Protocol.runtimeStatus(), _response(0x2c, [0, 0])),
      (TRacks204Protocol.configPage(0), _response(0x24, [0])),
      (TRacks204Protocol.meters(), _response(0x40, List.filled(6, 0))),
    ];

    for (final (request, truncated) in cases) {
      expect(
        ProtocolResponseMatcher.forRequest(request).matches(truncated),
        isFalse,
      );
    }
  });
}
