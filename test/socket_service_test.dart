import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

List<int> response(int command) {
  final body = [0x01, 0x00, 0x01, command];
  var checksum = 1;
  for (final byte in body) {
    checksum ^= byte;
  }
  return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
}

void main() {
  test('response timeout clears an incomplete false frame', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final requestSeen = Completer<void>();
    final peerSubscription = peer.listen((_) {
      if (!requestSeen.isCompleted) requestSeen.complete();
    });

    try {
      final received = service.dataStream.first.timeout(
        const Duration(seconds: 2),
      );
      service.enqueue(TRacks204Protocol.deviceInfo());
      await requestSeen.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x00, 0x01, 0xff, 0x99, 0x98]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 650));

      final valid = TRacks204Protocol.runtimeStatus();
      peer.add(valid);
      await peer.flush();

      expect(await received, valid);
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

  test('keepalive false header recovers at response timeout', () async {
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
      final received = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x40,
      ).timeout(const Duration(seconds: 2));
      service.startQueue(TRacks204Protocol.meters());
      await firstKeepalive.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x40]);
      await peer.flush();
      await secondKeepalive.future.timeout(const Duration(seconds: 2));

      final valid = response(0x40);
      peer.add(valid);
      await peer.flush();
      expect(await received, valid);
      service.stopQueue();
    } finally {
      await service.disconnect();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('stopQueue clears a partial keepalive before a direct request', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService()..setRefreshInterval(20);

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    final firstKeepalive = Completer<void>();
    final directRequest = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x40 && !firstKeepalive.isCompleted) {
          firstKeepalive.complete();
        }
        if (frame[5] == 0x14 && !directRequest.isCompleted) {
          directRequest.complete();
        }
      }
    });

    try {
      final received = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x14,
      ).timeout(const Duration(seconds: 2));
      service.startQueue(TRacks204Protocol.meters());
      await firstKeepalive.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x40]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      service.stopQueue();
      service.send(TRacks204Protocol.activePreset());
      await directRequest.future.timeout(const Duration(seconds: 1));

      final valid = response(0x14);
      peer.add(valid);
      await peer.flush();
      expect(await received, valid);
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

  test('direct config retry recovers from incomplete false response', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final service = SocketService();

    await service.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var requestCount = 0;
    final firstRequest = Completer<void>();
    final secondRequest = Completer<void>();
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] != 0x27) continue;
        requestCount++;
        if (requestCount == 1) firstRequest.complete();
        if (requestCount == 2) secondRequest.complete();
      }
    });
    var timeoutCount = 0;
    final firstTimeout = Completer<void>();

    try {
      service.send(
        TRacks204Protocol.configPage(0),
        onTimeout: () {
          timeoutCount++;
          firstTimeout.complete();
        },
      );
      await firstRequest.future.timeout(const Duration(seconds: 1));

      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x24]);
      await peer.flush();
      await firstTimeout.future.timeout(const Duration(seconds: 2));
      expect(timeoutCount, 1);

      final configResponse = service.dataStream.firstWhere(
        (frame) => frame.length > 5 && frame[5] == 0x24,
      ).timeout(const Duration(seconds: 2));
      service.send(
        TRacks204Protocol.configPage(1),
        onTimeout: () => timeoutCount++,
      );
      await secondRequest.future.timeout(const Duration(seconds: 1));

      // Remainder of the abandoned false frame arrives after the retry. It has
      // no new header and cannot satisfy the fresh 0x24 expectation.
      peer.add([0xaa, 0xbb, 0x10, 0x03, 0x00]);
      await peer.flush();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(timeoutCount, 1);

      final valid = response(0x24);
      peer.add(valid);
      await peer.flush();
      expect(await configResponse, valid);
      await Future<void>.delayed(const Duration(milliseconds: 550));
      expect(timeoutCount, 1);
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

  test('coalesced stale ACK cannot release the next queued command', () async {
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
      peer.add([...ack, ...ack]);
      await peer.flush();
      await secondPing.future.timeout(const Duration(seconds: 1));

      service.enqueue(TRacks204Protocol.deviceInfo());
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
