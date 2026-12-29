import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

List<int> response(int command, [List<int>? payload]) {
  final responsePayload = payload ??
      switch (command) {
        0x13 => 'DSP204 V0104P'.codeUnits,
        0x14 => <int>[0],
        0x22 => List<int>.filled(20, 0),
        0x24 => <int>[0, 0],
        0x29 => <int>[0, ...'U01'.padRight(14).codeUnits],
        0x2c => List<int>.filled(6, 0),
        0x40 => List<int>.filled(38, 0),
        _ => const <int>[],
      };
  final body = [
    0x01,
    0x00,
    responsePayload.length + 1,
    command,
    ...responsePayload,
  ];
  var checksum = 1;
  for (final byte in body) {
    checksum ^= byte;
  }
  return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
}

class ThrowingSocketService extends SocketService {
  bool failWrites = false;

  @override
  void addToSocket(List<int> command) {
    if (failWrites) throw StateError('synthetic socket add failure');
    super.addToSocket(command);
  }
}

class ControlledConnectSocketService extends SocketService {
  final List<Completer<Socket>> pendingConnections = [];

  @override
  Future<Socket> openSocket(String host, int port) {
    return pendingConnections.removeAt(0).future;
  }
}

void main() {
  test('pending connect is exclusive and disconnect permits clean retry', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = <Socket>[];
    final firstAccepted = Completer<void>();
    final secondAccepted = Completer<void>();
    final serverSubscription = server.listen((socket) {
      accepted.add(socket);
      if (accepted.length == 1) firstAccepted.complete();
      if (accepted.length == 2) secondAccepted.complete();
    });
    final service = ControlledConnectSocketService();
    final firstCandidate = Completer<Socket>();
    service.pendingConnections.add(firstCandidate);

    final firstConnect = service.connect('first.invalid', 9761);
    await expectLater(
      service.connect('overlap.invalid', 9761),
      throwsStateError,
    );
    await service.disconnect();
    final rawFirst = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    await firstAccepted.future.timeout(const Duration(seconds: 1));
    firstCandidate.complete(rawFirst);
    await expectLater(firstConnect, throwsStateError);
    expect(service.isConnected, isFalse);

    final secondCandidate = Completer<Socket>();
    service.pendingConnections.add(secondCandidate);
    final retry = service.connect('retry.invalid', 9761);
    final rawSecond = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    secondCandidate.complete(rawSecond);
    await retry;
    expect(service.isConnected, isTrue);

    await service.disconnect();
    for (final socket in accepted) {
      await socket.close();
    }
    await serverSubscription.cancel();
    await server.close();
  });

  test('queued synchronous add failure disconnects without later traffic', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = ThrowingSocketService();
    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    var peerBytes = 0;
    final peerSubscription = peer.listen((bytes) => peerBytes += bytes.length);

    service.failWrites = true;
    service.enqueue(TRacks204Protocol.deviceInfo());
    expect(service.isConnected, isFalse);
    final sent = service.packetsSent;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.packetsSent, sent);
    expect(peerBytes, 0);

    await peerSubscription.cancel();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  });

  test('keepalive synchronous add failure disconnects without retry', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = ThrowingSocketService()..setRefreshInterval(20);
    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    var peerBytes = 0;
    final peerSubscription = peer.listen((bytes) => peerBytes += bytes.length);

    service.failWrites = true;
    expect(service.startQueue(TRacks204Protocol.meters()), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(service.isConnected, isFalse);
    expect(service.packetsSent, 0);
    expect(peerBytes, 0);

    await peerSubscription.cancel();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  });

  test('response timeout aborts queued work and disconnects', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var deviceInfoCount = 0;
    var activePresetCount = 0;
    final requestSeen = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x13) {
          deviceInfoCount++;
          if (!requestSeen.isCompleted) requestSeen.complete();
        }
        if (frame[5] == 0x14) activePresetCount++;
      }
    });

    try {
      service.enqueueAll([
        TRacks204Protocol.deviceInfo(),
        TRacks204Protocol.activePreset(),
      ]);
      await requestSeen.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x00, 0x01, 0xff, 0x99, 0x98]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 650));

      expect(service.isConnected, isFalse);
      expect(deviceInfoCount, 1);
      expect(activePresetCount, 0);
      try {
        peer.add(response(0x13));
        await peer.flush();
      } on Object {
        // The fail-closed peer may already have observed the local close.
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(activePresetCount, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('keepalive waits for its correlated response without overlap', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService()..setRefreshInterval(20);

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var keepaliveCount = 0;
    final firstKeepalive = Completer<void>();
    final secondKeepalive = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] != 0x40) continue;
        keepaliveCount++;
        if (keepaliveCount == 1) firstKeepalive.complete();
        if (keepaliveCount == 2) secondKeepalive.complete();
      }
    });

    try {
      service.startQueue(TRacks204Protocol.meters());
      await firstKeepalive.future.timeout(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(keepaliveCount, 1);

      peer.add(response(0x2c));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(keepaliveCount, 1);

      peer.add(response(0x40));
      await peer.flush();
      await secondKeepalive.future.timeout(const Duration(seconds: 1));
      expect(keepaliveCount, 2);
      service.stopQueue();
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('keepalive false header fails closed without another poll', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService()..setRefreshInterval(20);

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var keepaliveCount = 0;
    final firstKeepalive = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] != 0x40) continue;
        keepaliveCount++;
        if (keepaliveCount == 1) firstKeepalive.complete();
      }
    });

    try {
      service.startQueue(TRacks204Protocol.meters());
      await firstKeepalive.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x40]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 650));

      expect(service.isConnected, isFalse);
      expect(keepaliveCount, 1);
      try {
        peer.add(response(0x40));
        await peer.flush();
      } on Object {
        // Expected when the timeout close is already visible to the peer.
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(keepaliveCount, 1);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('stopQueue fails closed while a keepalive response is pending', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService()..setRefreshInterval(20);

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    final firstKeepalive = Completer<void>();
    var directRequestCount = 0;
    final peerSubscription = peer.listen(
      (bytes) {
        for (final frame in decoder.add(bytes)) {
          if (frame[5] == 0x40 && !firstKeepalive.isCompleted) {
            firstKeepalive.complete();
          }
          if (frame[5] == 0x14) directRequestCount++;
        }
      },
      onError: (_) {},
    );

    try {
      service.startQueue(TRacks204Protocol.meters());
      await firstKeepalive.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x40]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(service.stopQueue(), isFalse);
      expect(service.isConnected, isFalse);
      expect(
        () => service.send(TRacks204Protocol.activePreset()),
        throwsStateError,
      );
      try {
        peer.add(response(0x40));
        await peer.flush();
      } on Object {
        // The fail-closed transport may already be closed at the peer.
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(directRequestCount, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('direct config read ignores unrelated response and accepts 0x24', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    final requestSeen = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x27 && !requestSeen.isCompleted) {
          requestSeen.complete();
        }
      }
    });
    var timeoutCount = 0;

    try {
      final configResponse = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x24,
      ).timeout(const Duration(seconds: 2));
      service.send(
        TRacks204Protocol.configPage(0),
        onTimeout: () => timeoutCount++,
      );
      await requestSeen.future.timeout(const Duration(seconds: 1));

      peer.add(response(0x40));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(timeoutCount, 0);

      final valid = response(0x24);
      peer.add(valid);
      await peer.flush();
      expect(await configResponse, valid);
      await Future<void>.delayed(const Duration(milliseconds: 550));
      expect(timeoutCount, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('new direct request discards idle partial response residue', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    final requestSeen = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x27 && !requestSeen.isCompleted) {
          requestSeen.complete();
        }
      }
    });
    var timeoutCount = 0;

    try {
      final stale = response(0x24);
      peer.add(stale.sublist(0, 5));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final received = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x24,
      ).timeout(const Duration(seconds: 2));
      service.send(
        TRacks204Protocol.configPage(0),
        onTimeout: () => timeoutCount++,
      );
      await requestSeen.future.timeout(const Duration(seconds: 1));

      peer.add(stale.sublist(5));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(timeoutCount, 0);

      final valid = response(0x24);
      peer.add(valid);
      await peer.flush();
      expect(await received, valid);
      await Future<void>.delayed(const Duration(milliseconds: 550));
      expect(timeoutCount, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('disconnect cancels a direct response timeout callback', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    final requestSeen = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x13 && !requestSeen.isCompleted) {
          requestSeen.complete();
        }
      }
    });
    var timeoutCount = 0;

    try {
      service.send(
        TRacks204Protocol.deviceInfo(),
        onTimeout: () => timeoutCount++,
      );
      await requestSeen.future.timeout(const Duration(seconds: 1));
      await service.disconnect();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(timeoutCount, 0);
    } finally {
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('coalesced duplicate generic ACKs fail closed before next write', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var pingCount = 0;
    var deviceInfoCount = 0;
    final firstPing = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x12) {
          pingCount++;
          if (pingCount == 1) firstPing.complete();
        }
        if (frame[5] == 0x13) {
          deviceInfoCount++;
        }
      }
    }, onError: (_) {});

    try {
      service.enqueueAll([
        TRacks204Protocol.ping(),
        TRacks204Protocol.ping(),
      ]);
      await firstPing.future.timeout(const Duration(seconds: 1));

      final ack = response(0x01);
      peer.add([...ack, ...ack]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(service.isConnected, isFalse);
      expect(pingCount, 1);
      expect(deviceInfoCount, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('offline queue submissions are discarded before a later connect', () async {
    final service = SocketService();
    expect(service.enqueue(TRacks204Protocol.ping()), isFalse);
    expect(
      service.enqueueAll([
        TRacks204Protocol.ping(),
        TRacks204Protocol.deviceInfo(),
      ]),
      isFalse,
    );

    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    var peerBytes = 0;
    final peerSubscription = peer.listen((bytes) => peerBytes += bytes.length);

    try {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(peerBytes, 0);
      expect(service.packetsSent, 0);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('consecutive generic writes wait for the named quiet period', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var pingCount = 0;
    final firstPing = Completer<void>();
    final secondPing = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] != 0x12) continue;
        pingCount++;
        if (pingCount == 1) firstPing.complete();
        if (pingCount == 2) secondPing.complete();
      }
    });

    try {
      service.enqueueAll([
        TRacks204Protocol.ping(),
        TRacks204Protocol.ping(),
      ]);
      await firstPing.future.timeout(const Duration(seconds: 1));
      peer.add(response(0x01));
      await peer.flush();

      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(pingCount, 1);
      await secondPing.future.timeout(const Duration(seconds: 1));
      expect(pingCount, 2);

      peer.add(response(0x01));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(service.isConnected, isTrue);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('queue-to-direct transition preserves generic ACK quiescence', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var pingCount = 0;
    final firstPing = Completer<void>();
    final directPing = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] != 0x12) continue;
        pingCount++;
        if (pingCount == 1) firstPing.complete();
        if (pingCount == 2) directPing.complete();
      }
    });

    try {
      service.enqueue(TRacks204Protocol.ping());
      await firstPing.future.timeout(const Duration(seconds: 1));
      final ackReceived = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x01,
      );
      peer.add(response(0x01));
      await peer.flush();
      await ackReceived.timeout(const Duration(seconds: 1));

      expect(service.stopQueue(), isTrue);
      service.send(TRacks204Protocol.ping());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(pingCount, 1);

      await directPing.future.timeout(const Duration(seconds: 1));
      expect(pingCount, 2);
      peer.add(response(0x01));
      await peer.flush();
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('a delayed generic ACK near the quiet-period boundary fails closed', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var pingCount = 0;
    final firstPing = Completer<void>();
    final peerSubscription = peer.listen(
      (bytes) {
        for (final frame in decoder.add(bytes)) {
          if (frame[5] != 0x12) continue;
          pingCount++;
          if (pingCount == 1) firstPing.complete();
        }
      },
      onError: (_) {},
    );

    try {
      service.enqueueAll([
        TRacks204Protocol.ping(),
        TRacks204Protocol.ping(),
      ]);
      await firstPing.future.timeout(const Duration(seconds: 1));
      final ack = response(0x01);
      peer.add(ack);
      await peer.flush();

      // 400 ms is deliberately close to, but below, the documented 500 ms
      // response-timeout-derived quiescence boundary.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(pingCount, 1);
      peer.add(ack);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(service.isConnected, isFalse);
      expect(pingCount, 1);
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('stale ACK fragment cannot cross a response-window boundary', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var pingCount = 0;
    var deviceInfoCount = 0;
    final firstPing = Completer<void>();
    final secondPing = Completer<void>();
    final deviceInfo = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x12) {
          pingCount++;
          if (pingCount == 1) firstPing.complete();
          if (pingCount == 2) secondPing.complete();
        }
        if (frame[5] == 0x13) {
          deviceInfoCount++;
          if (!deviceInfo.isCompleted) deviceInfo.complete();
        }
      }
    });

    try {
      service.enqueueAll([
        TRacks204Protocol.ping(),
        TRacks204Protocol.ping(),
      ]);
      await firstPing.future.timeout(const Duration(seconds: 1));

      final ack = response(0x01);
      peer.add([...ack, ...ack.sublist(0, 5)]);
      await peer.flush();
      await secondPing.future.timeout(const Duration(seconds: 1));

      service.enqueue(TRacks204Protocol.deviceInfo());
      peer.add(ack.sublist(5));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(deviceInfoCount, 0);

      peer.add(response(0x01));
      await peer.flush();
      await deviceInfo.future.timeout(const Duration(seconds: 1));
      expect(deviceInfoCount, 1);

      peer.add(response(0x13));
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });
}
