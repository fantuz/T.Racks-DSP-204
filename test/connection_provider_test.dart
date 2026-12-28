import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/providers/connection_provider.dart';
import 'package:dsp/devices/t_racks408/services/protocol_frame_decoder.dart';
import 'package:dsp/devices/t_racks408/services/protocol_service.dart';
import 'package:dsp/devices/t_racks408/services/socket_service.dart';

List<int> _response(int command, [List<int> payload = const []]) {
  final body = [0x01, 0x00, payload.length + 1, command, ...payload];
  var checksum = 1;
  for (final byte in body) {
    checksum ^= byte;
  }
  return [0x10, 0x02, ...body, 0x10, 0x03, checksum];
}

List<int> _responseForRequest(List<int> request) {
  final command = request[5];
  final expected = expectedResponseCommand(command);
  final payload = switch (expected) {
    0x13 => 'DSP204 V0104P'.codeUnits,
    0x2c => List<int>.filled(6, 0),
    0x22 => List<int>.filled(20, 0),
    0x14 => <int>[0],
    0x29 => <int>[request.length > 6 ? request[6] : 0, ...'U01'.codeUnits],
    0x24 => <int>[request.length > 6 ? request[6] : 0],
    _ => const <int>[],
  };
  return _response(expected, payload);
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(predicate(), isTrue, reason: 'condition not reached before $timeout');
}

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
      final sentAfterTimeout = socket.packetsSent;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(socket.packetsSent, sentAfterTimeout);
    } finally {
      provider.dispose();
      socket.dispose();
      await peer.close();
      await server.close();
    }
  });

  test('startup peer close exits loading and records the cause', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;

    try {
      await peer.first.timeout(const Duration(seconds: 1));
      await peer.close();
      await _waitUntil(() => !provider.isLoading);

      expect(socket.isConnected, isFalse);
      expect(provider.connectionStatus, 'Initialization failed: connection closed');
      expect(
        provider.exportDebugLogText(includeTimestamps: false),
        contains('Initialization failed: connection closed'),
      );
    } finally {
      provider.dispose();
      socket.dispose();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('startup close between commands reports socket unavailable', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final firstResponseProcessed = Completer<void>();
    void observeProgress() {
      if (provider.initProgress > 0 && !firstResponseProcessed.isCompleted) {
        firstResponseProcessed.complete();
      }
    }
    provider.addListener(observeProgress);

    try {
      await peer.first.timeout(const Duration(seconds: 1));
      peer.add(_response(0x10));
      await peer.flush();
      await firstResponseProcessed.future.timeout(const Duration(seconds: 1));
      await peer.close();
      await _waitUntil(() => !provider.isLoading);

      expect(socket.isConnected, isFalse);
      expect(provider.connectionStatus, 'Initialization failed: socket unavailable');
      expect(
        provider.exportDebugLogText(includeTimestamps: false),
        contains('Initialization failed: socket unavailable'),
      );
    } finally {
      provider.removeListener(observeProgress);
      provider.dispose();
      socket.dispose();
      await serverSubscription.cancel();
      await server.close();
    }
  });

  test('preset peer close aborts without restarting keepalive', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService()..setRefreshInterval(20);
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var closeOnPresetRequest = false;
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (closeOnPresetRequest && frame[5] != 0x40) {
          unawaited(peer.close());
          continue;
        }
        peer.add(_responseForRequest(frame));
      }
    });

    try {
      await _waitUntil(
        () => provider.isSocketConnected && !provider.isLoading,
        timeout: const Duration(seconds: 12),
      );
      closeOnPresetRequest = true;
      provider.loadPreset(0);
      await _waitUntil(() => !provider.isLoading);

      expect(socket.isConnected, isFalse);
      expect(
        provider.exportDebugLogText(includeTimestamps: false),
        contains('Preset operation failed: connection closed'),
      );
      final sentAfterAbort = socket.packetsSent;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(socket.packetsSent, sentAfterAbort);
    } finally {
      provider.dispose();
      socket.dispose();
      await peerSubscription.cancel();
      await serverSubscription.cancel();
      await server.close();
    }
  });
}
