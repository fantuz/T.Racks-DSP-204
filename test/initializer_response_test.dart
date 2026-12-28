import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/protocol.dart';
import 'package:dsp/initialize.dart';

void main() {
  List<int> response(int command, [List<int> payload = const []]) => [
    0x10,
    0x02,
    0x01,
    0x00,
    payload.length + 1,
    command,
    ...payload,
    0x10,
    0x03,
    0x00,
  ];

  test('does not advance initialization for an unsolicited complete frame', () {
    final initializer = DSPInitializer();
    initializer.markCommandSent(TRacksProto.requestDeviceInfo);

    expect(initializer.processStartupResponse(response(0x40)), isFalse);
    expect(initializer.currentIndex, 0);
    expect(initializer.isWaitingForResponse, isTrue);

    expect(
      initializer.processStartupResponse(
        response(0x13, 'DSP204 V0104P'.codeUnits),
      ),
      isTrue,
    );
    expect(initializer.currentIndex, 1);
    expect(initializer.isWaitingForResponse, isFalse);
  });

  test('maps configuration request 0x27 to response 0x24', () {
    final initializer = DSPInitializer();
    initializer.markCommandSent(TRacksProto.configDumpCommands.first);

    expect(initializer.processStartupResponse(response(0x27)), isFalse);
    expect(initializer.processStartupResponse(response(0x24, [0])), isTrue);
  });
}
