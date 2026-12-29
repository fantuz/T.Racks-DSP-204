import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/providers/connection_provider.dart';
import 'package:dsp/devices/t_racks408/providers/device_provider.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';
import 'package:dsp/devices/t_racks408/services/protocol_service.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

typedef ScheduleWrite = void Function(DeviceProvider provider);

List<int> _ack() {
  final body = [0x01, 0x00, 0x01, 0x01];
  var checksum = 1;
  for (final byte in body) {
    checksum ^= byte;
  }
  return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(predicate(), isTrue, reason: 'condition not reached before $timeout');
}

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

  test(
    'gain debounce preserves queued phase and mute and keeps latest gain',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = Completer<Socket>();
      final serverSubscription = server.listen(accepted.complete);
      final socket = SocketService();
      final protocol = ProtocolService();
      final device = DeviceProvider(socket, protocol);

      await socket.connect(InternetAddress.loopbackIPv4.address, server.port);
      final peer = await accepted.future;
      final decoder = ProtocolFrameDecoder();
      final requests = <List<int>>[];
      final peerSubscription = peer.listen((bytes) {
        for (final frame in decoder.add(bytes)) {
          requests.add(frame);
          peer.add(_ack());
        }
      });

      try {
        final firstAck = socket.dataStream.firstWhere(
          (frame) => frame.length > 5 && frame[5] == 0x01,
        );
        socket.enqueue(TRacks204Protocol.ping());
        await firstAck.timeout(const Duration(seconds: 1));

        // Both unrelated controls wait behind the generic-ACK guard. The gain
        // debounce may replace only same-channel queued gains, never these.
        final phase = protocol.buildPhaseCommand('In A', true);
        final mute = protocol.buildMuteCommand('In A', true);
        expect(socket.enqueue(phase), isTrue);
        expect(socket.enqueue(mute), isTrue);
        expect(
          socket.enqueue(protocol.buildGainCommand('In A', -6.0)),
          isTrue,
        );
        device.setGain('In A', -1.0);
        device.setGain('In A', -2.0);

        await _waitUntil(() => requests.length >= 5);
        expect(requests.map((frame) => frame[5]).toList(), [
          0x12,
          0x36,
          0x35,
          0x34,
          0x34,
        ]);
        expect(requests[1], phase);
        expect(requests[2], mute);
        final latestGain = protocol.buildGainCommand('In A', -2.0);
        expect(requests[3], latestGain);
        expect(requests[4], latestGain);
      } finally {
        await socket.disconnect();
        device.dispose();
        socket.dispose();
        await peerSubscription.cancel();
        await peer.close();
        await serverSubscription.cancel();
        await server.close();
      }
    },
  );
}
