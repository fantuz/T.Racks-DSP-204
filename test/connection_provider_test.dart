import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/providers/connection_provider.dart';
import 'package:dsp/devices/t_racks408/services/protocol_service.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

void main() {
  test('exports debug status messages as plain text', () {
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    provider.addDebugMessage('Connected - sending handshake...');

    expect(
      provider.exportDebugLogText(includeTimestamps: false),
      'Connected - sending handshake...',
    );

    provider.dispose();
    socket.dispose();
  });

  test('startup response timeout exits loading with a defined failure', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = server.first;
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted;

    try {
      await peer.first.timeout(const Duration(seconds: 1));
      peer.add([0x10, 0x02, 0x01, 0x00, 0xff, 0x10]);
      await peer.flush();

      for (var attempt = 0; attempt < 30 && provider.isLoading; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(provider.isLoading, isFalse);
      expect(
        provider.connectionStatus,
        'Initialization failed: response timeout',
      );
      expect(socket.isConnected, isFalse);
      expect(
        provider.exportDebugLogText(includeTimestamps: false),
        contains('Initialization failed: response timeout'),
      );
    } finally {
      provider.dispose();
      socket.dispose();
      await peer.close();
      await server.close();
    }
  });
}
