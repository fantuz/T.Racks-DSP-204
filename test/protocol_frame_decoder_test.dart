import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';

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

  test('does not let an incomplete false header pin a later valid frame', () {
    final decoder = ProtocolFrameDecoder();
    final valid = TRacks204Protocol.deviceInfo();
    final falseHeader = [0x10, 0x02, 0x00, 0x01, 0xff, 0x99, 0x98];

    expect(decoder.add([...falseHeader, ...valid]), [valid]);
  });

  test('matches only the expected response opcode', () {
    List<int> response(int command) {
      final body = [0x01, 0x00, 0x01, command];
      var checksum = 1;
      for (final byte in body) {
        checksum ^= byte;
      }
      return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
    }

    expect(expectedResponseCommand(0x12), 0x01);
    expect(expectedResponseCommand(0x20), 0x01);
    expect(expectedResponseCommand(0x21), 0x01);
    expect(expectedResponseCommand(0x26), 0x01);
    expect(expectedResponseCommand(0x27), 0x24);
    expect(expectedResponseCommand(0x34), 0x01);
    expect(protocolResponseMatches(0x01, response(0x40)), isFalse);
    expect(protocolResponseMatches(0x01, response(0x01)), isTrue);
    final corruptAck = response(0x01);
    corruptAck[8] ^= 0xff;
    expect(protocolResponseMatches(0x01, corruptAck), isFalse);
  });
}
