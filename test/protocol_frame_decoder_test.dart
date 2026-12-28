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
    final frame = [0x10, 0x02, ...body, 0x10, 0x03, 0x00];

    expect(protocolFooterIndex(frame), 9);
    expect(decoder.add(frame), [frame]);
  });
}
