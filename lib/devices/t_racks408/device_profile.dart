class DeviceProfile {
  final String id;
  final String displayName;
  final List<String> inputChannels;
  final List<String> outputChannels;
  final Map<String, int> channelIndexes;
  final Map<String, int> matrixInputBits;
  final int presetCount;
  final int configChunkCount;
  final int meterRecordCount;
  /// Wire meter-record index for each channel in [allChannels] order.
  ///
  /// This is deliberately separate from [channelIndexes]: some devices leave
  /// dynamics records between their input and output level records.
  final List<int> meterRecordIndexes;
  final List<int> configChunkSizes;
  final bool controlWritesValidated;

  const DeviceProfile({
    required this.id,
    required this.displayName,
    required this.inputChannels,
    required this.outputChannels,
    required this.channelIndexes,
    required this.matrixInputBits,
    required this.presetCount,
    required this.configChunkCount,
    required this.meterRecordCount,
    required this.meterRecordIndexes,
    this.configChunkSizes = const [],
    this.controlWritesValidated = true,
  });

  List<String> get allChannels => [...inputChannels, ...outputChannels];

  Map<int, String> get channelLabelsByIndex =>
      channelIndexes.map((label, index) => MapEntry(index, label));

  int? channelIndex(String label) => channelIndexes[label];

  int? meterRecordIndex(String label) {
    final channel = allChannels.indexOf(label);
    return channel < 0 ? null : meterRecordIndexes[channel];
  }

  bool isValidPresetSlot(int slot) => slot >= 0 && slot < presetCount;

  bool isValidConfigChunk(int chunk) =>
      chunk >= 0 && chunk < configChunkCount;

  int? get configSnapshotBytes => configChunkSizes.isEmpty
      ? null
      : configChunkSizes.fold<int>(0, (total, size) => total + size);
}

class DeviceProfiles {
  static const dsp408 = DeviceProfile(
    id: 't_racks_dsp_408',
    displayName: 't.racks DSP 408',
    inputChannels: ['In A', 'In B', 'In C', 'In D'],
    outputChannels: [
      'Out 1',
      'Out 2',
      'Out 3',
      'Out 4',
      'Out 5',
      'Out 6',
      'Out 7',
      'Out 8',
    ],
    channelIndexes: {
      'In A': 0x00,
      'In B': 0x01,
      'In C': 0x02,
      'In D': 0x03,
      'Out 1': 0x04,
      'Out 2': 0x05,
      'Out 3': 0x06,
      'Out 4': 0x07,
      'Out 5': 0x08,
      'Out 6': 0x09,
      'Out 7': 0x0A,
      'Out 8': 0x0B,
    },
    matrixInputBits: {'In A': 0x01, 'In B': 0x02, 'In C': 0x04, 'In D': 0x08},
    presetCount: 20,
    configChunkCount: 29,
    meterRecordCount: 12,
    meterRecordIndexes: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11],
  );

  /// Hardware-verified read-only shape of the DSP 204 running V1.04P.
  ///
  /// The wire meter response still contains twelve three-byte records. Only
  /// records 0, 1 and 4-7 are currently assigned to visible I/O channels; the
  /// remaining records are dynamics-related and intentionally left unnamed.
  /// Control writes stay disabled until their DSP 204 mappings are captured.
  static const dsp204 = DeviceProfile(
    id: 't_racks_dsp_204',
    displayName: 't.racks DSP 204',
    inputChannels: ['In A', 'In B'],
    outputChannels: ['Out 1', 'Out 2', 'Out 3', 'Out 4'],
    channelIndexes: {
      'In A': 0x00,
      'In B': 0x01,
      'Out 1': 0x04,
      'Out 2': 0x05,
      'Out 3': 0x06,
      'Out 4': 0x07,
    },
    matrixInputBits: {'In A': 0x01, 'In B': 0x02},
    presetCount: 20,
    configChunkCount: 15,
    meterRecordCount: 12,
    meterRecordIndexes: [0, 1, 4, 5, 6, 7],
    configChunkSizes: [
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      50,
      24,
    ],
    controlWritesValidated: false,
  );
}
