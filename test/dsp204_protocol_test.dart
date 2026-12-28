import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/device_profile.dart';

void main() {
  group('DSP 204 hardware profile', () {
    test('records verified channel, preset and snapshot bounds', () {
      const profile = DeviceProfiles.dsp204;

      expect(profile.inputChannels, ['In A', 'In B']);
      expect(profile.outputChannels, ['Out 1', 'Out 2', 'Out 3', 'Out 4']);
      expect(profile.channelIndex('Out 4'), 0x07);
      expect(profile.presetCount, 20);
      expect(profile.configChunkCount, 15);
      expect(profile.configSnapshotBytes, 724);
      expect(profile.meterRecordCount, 12);
      expect(profile.controlWritesValidated, isFalse);
    });
  });

  group('DSP 204 bounded read requests', () {
    test('builds the hardware-verified queries', () {
      expect(TRacks204Protocol.deviceInfo(), [
        0x10,
        0x02,
        0x00,
        0x01,
        0x01,
        0x13,
        0x10,
        0x03,
        0x12,
      ]);
      expect(TRacks204Protocol.activePreset()[5], 0x14);
      expect(TRacks204Protocol.presetOccupancy()[5], 0x22);
      expect(TRacks204Protocol.runtimeStatus()[5], 0x2c);
      expect(TRacks204Protocol.meters()[5], 0x40);
    });

    test('allows only slots 0 through 19', () {
      expect(TRacks204Protocol.presetName(0)[6], 0);
      expect(TRacks204Protocol.presetName(19)[6], 19);
      expect(() => TRacks204Protocol.presetName(-1), throwsRangeError);
      expect(() => TRacks204Protocol.presetName(20), throwsRangeError);
    });

    test('allows only configuration pages 0 through 14', () {
      expect(TRacks204Protocol.configPage(0)[6], 0);
      expect(TRacks204Protocol.configPage(14)[6], 14);
      expect(() => TRacks204Protocol.configPage(-1), throwsRangeError);
      expect(() => TRacks204Protocol.configPage(15), throwsRangeError);
    });

    test('does not classify session control as a read', () {
      expect(TRacks204Protocol.isReadOnlyRequest(TRacks204Protocol.login()), isFalse);
      expect(TRacks204Protocol.isSafeSessionRequest(TRacks204Protocol.login()), isTrue);
      expect(TRacks204Protocol.isReadOnlyRequest(TRacks204Protocol.configPage(14)), isTrue);
    });
  });
}
