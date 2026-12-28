import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks204/protocol.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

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
}
