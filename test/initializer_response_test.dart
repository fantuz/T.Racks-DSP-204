import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/protocol.dart';
import 'package:dsp/initialize.dart';

void main() {
  List<int> response(int command, [List<int> payload = const []]) {
    final body = [0x01, 0x00, payload.length + 1, command, ...payload];
    var checksum = 1;
    for (final byte in body) {
      checksum ^= byte;
    }
    return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
  }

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
    expect(initializer.processStartupResponse(response(0x24, [1])), isFalse);
    expect(initializer.processStartupResponse(response(0x24, [0])), isFalse);
    expect(initializer.processStartupResponse(response(0x24, [0, 0])), isTrue);
  });

  test('preset-name response must match the requested slot', () {
    final initializer = DSPInitializer();
    initializer.markCommandSent(TRacksProto.loadAllPresetsCommands[7]);

    expect(
      initializer.processStartupResponse(
        response(0x29, [6, ...'U07'.padRight(14).codeUnits]),
      ),
      isFalse,
    );
    expect(initializer.currentIndex, 0);
    expect(initializer.isWaitingForResponse, isTrue);

    expect(
      initializer.processStartupResponse(
        response(0x29, [7, ...'U08'.padRight(14).codeUnits]),
      ),
      isTrue,
    );
  });

  test('accepts generic ACK 0x01 for both initializer pings', () {
    final initializer = DSPInitializer();

    for (final ping in TRacksProto.pingCommands) {
      final before = initializer.currentIndex;
      initializer.markCommandSent(ping);

      expect(initializer.processStartupResponse(response(0x12)), isFalse);
      expect(initializer.currentIndex, before);
      expect(initializer.isWaitingForResponse, isTrue);

      expect(initializer.processStartupResponse(response(0x01)), isTrue);
      expect(initializer.currentIndex, before + 1);
      expect(initializer.isWaitingForResponse, isFalse);
    }
  });

  test('failed send does not advance or open an initializer window', () {
    final initializer = DSPInitializer();

    expect(
      () => initializer.sendNextCommand(
        isSocketAvailable: () => true,
        sendToSocket: (_) => throw StateError('synthetic send failure'),
        logDebug: (_) {},
        onComplete: () {},
      ),
      throwsStateError,
    );
    expect(initializer.currentIndex, 0);
    expect(initializer.isWaitingForResponse, isFalse);
  });
}
