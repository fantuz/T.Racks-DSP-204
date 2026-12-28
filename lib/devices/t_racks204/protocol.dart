import '../t_racks408/device_profile.dart';

/// Bounded, hardware-verified DSP 204 requests.
///
/// This deliberately exposes no parameter, preset-store, EEPROM, reset or
/// test-tone writes. Login (0x10) and logout (0x11) change only the temporary
/// PC-control session state and bracket the read-only requests.
class TRacks204Protocol {
  static const profile = DeviceProfiles.dsp204;

  static const readOnlyCommandCodes = <int>{
    0x12, // ping/ack
    0x13, // firmware/device version
    0x14, // active preset slot
    0x22, // preset occupancy map
    0x27, // configuration page
    0x29, // preset name
    0x2c, // runtime/lock status
    0x40, // meter/status records
  };

  static const sessionControlCommandCodes = <int>{0x10, 0x11};

  static List<int> _request(int command, [List<int> arguments = const []]) {
    final payload = [command, ...arguments];
    final body = [0x00, 0x01, payload.length, ...payload];
    var checksum = 1;
    for (final byte in body) {
      checksum ^= byte;
    }
    return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
  }

  static List<int> login() => _request(0x10);
  static List<int> logout() => _request(0x11);
  static List<int> ping() => _request(0x12);
  static List<int> deviceInfo() => _request(0x13);
  static List<int> activePreset() => _request(0x14);
  static List<int> presetOccupancy() => _request(0x22);
  static List<int> runtimeStatus() => _request(0x2c);
  static List<int> meters() => _request(0x40);

  static List<int> presetName(int slot) {
    if (!profile.isValidPresetSlot(slot)) {
      throw RangeError.range(slot, 0, profile.presetCount - 1, 'slot');
    }
    return _request(0x29, [slot]);
  }

  static List<int> configPage(int page) {
    if (!profile.isValidConfigChunk(page)) {
      throw RangeError.range(page, 0, profile.configChunkCount - 1, 'page');
    }
    return _request(0x27, [page]);
  }

  static bool isReadOnlyRequest(List<int> frame) =>
      frame.length >= 9 && readOnlyCommandCodes.contains(frame[5]);

  static bool isSafeSessionRequest(List<int> frame) =>
      frame.length >= 9 &&
      (readOnlyCommandCodes.contains(frame[5]) ||
          sessionControlCommandCodes.contains(frame[5]));

  /// A conservative discovery sequence suitable for a USB-to-web bridge.
  /// Preset names and configuration pages can be requested on demand.
  static List<List<int>> discoverySequence() => [
    login(),
    ping(),
    deviceInfo(),
    activePreset(),
    presetOccupancy(),
    runtimeStatus(),
    meters(),
  ];
}
