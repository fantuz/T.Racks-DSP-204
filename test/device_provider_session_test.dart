import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/providers/connection_provider.dart';
import 'package:dsp/devices/t_racks408/providers/device_provider.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';
import 'package:dsp/devices/t_racks408/services/protocol_service.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

typedef ScheduleWrite = void Function(DeviceProvider provider);

Future<void> _expectDebouncedWriteDiscarded(ScheduleWrite schedule) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final peers = <Socket>[];
  final secondAccepted = Completer<void>();
  final secondCommands = <int>[];
  final peerSubscriptions = <StreamSubscription<List<int>>>[];
  final serverSubscription = server.listen((peer) {
    peers.add(peer);
    final decoder = ProtocolFrameDecoder();
    peerSubscriptions.add(
      peer.listen(
        (bytes) {
          for (final frame in decoder.add(bytes)) {
            if (peers.length >= 2 && identical(peer, peers[1])) {
              secondCommands.add(frame[5]);
            }
          }
        },
        onError: (_) {},
      ),
    );
    if (peers.length == 2) secondAccepted.complete();
  });
  final socket = SocketService();
  final protocol = ProtocolService();
  final connection = ConnectionProvider(socket, protocol);
  final device = DeviceProvider(socket, protocol);
  connection.deviceProvider = device;

  try {
    await connection.connect(InternetAddress.loopbackIPv4.address, server.port);
    schedule(device);

    // Reconnect before the 50 ms debounce callback. The replacement session
    // must retain only its startup handshake; the old write may not enter it.
    await connection.connect(InternetAddress.loopbackIPv4.address, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(secondCommands, [0x10]);
    expect(connection.isLoading, isTrue);
  } finally {
    await connection.disconnect();
    connection.dispose();
    device.dispose();
    socket.dispose();
    for (final subscription in peerSubscriptions) {
      await subscription.cancel();
    }
    for (final peer in peers) {
      await peer.close();
    }
    await serverSubscription.cancel();
    await server.close();
  }
}

void main() {
  test('stale debounced gain is discarded across reconnect', () async {
    await _expectDebouncedWriteDiscarded(
      (provider) => provider.setGain('In A', -1.0),
    );
  });

  test('stale debounced GEQ is discarded across reconnect', () async {
    await _expectDebouncedWriteDiscarded(
      (provider) => provider.setGeqBand('In A', 0, 1.0),
    );
  });

  test('stale debounced PEQ is discarded across reconnect', () async {
    await _expectDebouncedWriteDiscarded(
      (provider) => provider.setPeqBand(
        'Out 1',
        0,
        gainDb: 1.0,
        freqRaw: 100,
        qRaw: 10,
        type: 0,
        bypass: false,
      ),
    );
  });
}
