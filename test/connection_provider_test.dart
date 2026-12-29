import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:dsp/devices/t_racks408/device_profile.dart';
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
    0x29 => <int>[
        request.length > 6 ? request[6] : 0,
        ...'U01'.padRight(14).codeUnits,
      ],
    0x24 => <int>[request.length > 6 ? request[6] : 0, 0],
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

class _ControlledSocketService extends SocketService {
  final List<Completer<Socket>> pendingConnections = [];

  @override
  Future<Socket> openSocket(String host, int port) {
    return pendingConnections.removeAt(0).future;
  }
}

class _DelayedDisconnectSocketService extends SocketService {
  Completer<void>? disconnectGate;

  @override
  Future<void> disconnect() async {
    await super.disconnect();
    final gate = disconnectGate;
    if (gate != null) await gate.future;
  }
}

Future<void> _expectQueuedGuardBlocksPreset({required bool save}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final peers = <Socket>[];
  final secondAccepted = Completer<void>();
  final subscriptions = <StreamSubscription<List<int>>>[];
  final firstCommands = <int>[];
  final secondCommands = <int>[];
  final serverSubscription = server.listen((peer) {
    peers.add(peer);
    final index = peers.length - 1;
    final decoder = ProtocolFrameDecoder();
    subscriptions.add(
      peer.listen(
        (bytes) {
          for (final frame in decoder.add(bytes)) {
            final commands = index == 0 ? firstCommands : secondCommands;
            commands.add(frame[5]);
            if (index == 0) peer.add(_responseForRequest(frame));
          }
        },
        onError: (_) {},
      ),
    );
    if (index == 1) secondAccepted.complete();
  });
  final socket = SocketService();
  final protocol = ProtocolService();
  final provider = ConnectionProvider(socket, protocol);

  try {
    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await _waitUntil(
      () => provider.isSocketConnected && !provider.isLoading,
      timeout: const Duration(seconds: 12),
    );

    // Initialization ends with a generic ACK, so its 500 ms quiescence guard
    // is active. Queue a generic control write behind it, then request a
    // preset transition. The queued control may not be silently discarded.
    expect(
      socket.enqueue(protocol.buildPhaseCommand('In A', true)),
      isTrue,
    );
    if (save) {
      provider.savePreset(0, 'Guarded');
    } else {
      provider.loadPreset(0);
    }

    expect(socket.isConnected, isFalse);
    expect(provider.isLoading, isFalse);
    expect(firstCommands.where((command) => command == 0x36), isEmpty);
    expect(firstCommands.where((command) => command == 0x20), isEmpty);
    expect(firstCommands.where((command) => command == 0x26), isEmpty);
    expect(
      provider.exportDebugLogText(includeTimestamps: false),
      contains('pending DSP work; reconnect required'),
    );

    // Recovery is an explicit reconnect/resynchronization. No abandoned
    // control or preset command may cross into the replacement session.
    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    await _waitUntil(() => secondCommands.isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(secondCommands, [0x10]);
    expect(provider.isLoading, isTrue);
  } finally {
    await provider.disconnect();
    provider.dispose();
    socket.dispose();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    for (final peer in peers) {
      await peer.close();
    }
    await serverSubscription.cancel();
    await server.close();
  }
}

Future<void> _expectDsp204PresetWriteRejected({required bool save}) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final accepted = Completer<Socket>();
  final serverSubscription = server.listen(accepted.complete);
  final socket = SocketService();
  final provider = ConnectionProvider(
    socket,
    ProtocolService(profile: DeviceProfiles.dsp204),
  );
  final commands = <int>[];

  await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
  final peer = await accepted.future;
  final decoder = ProtocolFrameDecoder();
  final peerSubscription = peer.listen((bytes) {
    for (final frame in decoder.add(bytes)) {
      commands.add(frame[5]);
      peer.add(_responseForRequest(frame));
    }
  });

  try {
    await _waitUntil(
      () => provider.isSocketConnected && !provider.isLoading,
      timeout: const Duration(seconds: 12),
    );
    final sessionEpoch = socket.sessionEpoch;
    final presetCommandsBefore = commands
        .where((command) => command == 0x20 || command == 0x21 || command == 0x26)
        .length;

    if (save) {
      provider.savePreset(0, 'Blocked');
    } else {
      provider.loadPreset(0);
    }
    await Future<void>.delayed(const Duration(milliseconds: 700));

    expect(socket.isConnected, isTrue);
    expect(socket.sessionEpoch, sessionEpoch);
    expect(provider.isLoading, isFalse);
    expect(
      commands
          .where(
            (command) =>
                command == 0x20 || command == 0x21 || command == 0x26,
          )
          .length,
      presetCommandsBefore,
    );
    expect(
      provider.exportDebugLogText(includeTimestamps: false),
      contains(
        'Preset operation rejected: t.racks DSP 204 is decode-only in this '
        'DSP408 provider',
      ),
    );
  } finally {
    await provider.disconnect();
    provider.dispose();
    socket.dispose();
    await peerSubscription.cancel();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  }
}

void main() {
  test('DSP204 provider preset load emits no preset write', () async {
    await _expectDsp204PresetWriteRejected(save: false);
  });

  test('DSP204 provider preset save emits no preset write', () async {
    await _expectDsp204PresetWriteRejected(save: true);
  });

  test('provider rejects overlapping connection attempts', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen((socket) {
      if (!accepted.isCompleted) accepted.complete(socket);
    });
    final socket = _ControlledSocketService();
    final candidate = Completer<Socket>();
    socket.pendingConnections.add(candidate);
    final provider = ConnectionProvider(socket, ProtocolService());

    final first = provider.connect('pending.invalid', 9761);
    await expectLater(
      provider.connect('overlap.invalid', 9761),
      throwsStateError,
    );
    await provider.disconnect();
    final raw = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
    final peer = await accepted.future;
    candidate.complete(raw);
    await expectLater(first, throwsStateError);
    expect(provider.isLoading, isFalse);
    expect(provider.connectionStatus, 'Disconnected');

    provider.dispose();
    socket.dispose();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  });

  test('stale disconnect completion cannot overwrite a replacement connect', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    final secondAccepted = Completer<void>();
    final serverSubscription = server.listen((peer) {
      peers.add(peer);
      if (peers.length == 2) secondAccepted.complete();
    });
    final socket = _DelayedDisconnectSocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final gate = Completer<void>();
    socket.disconnectGate = gate;
    final staleDisconnect = provider.disconnect();
    await _waitUntil(() => !socket.isConnected);

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    expect(provider.isLoading, isTrue);
    expect(socket.isConnected, isTrue);

    gate.complete();
    await staleDisconnect;
    expect(provider.isLoading, isTrue);
    expect(socket.isConnected, isTrue);
    expect(provider.connectionStatus, isNot('Disconnected'));

    socket.disconnectGate = null;
    await provider.disconnect();
    provider.dispose();
    socket.dispose();
    for (final peer in peers) {
      await peer.close();
    }
    await serverSubscription.cancel();
    await server.close();
  });

  test('overlapping disconnect completions remain deterministic', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = _DelayedDisconnectSocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final gate = Completer<void>();
    socket.disconnectGate = gate;

    final first = provider.disconnect();
    await _waitUntil(() => !socket.isConnected);
    final second = provider.disconnect();
    gate.complete();
    await Future.wait([first, second]);

    expect(provider.isLoading, isFalse);
    expect(provider.connectionStatus, 'Disconnected');
    expect(socket.isConnected, isFalse);

    socket.disconnectGate = null;
    provider.dispose();
    socket.dispose();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  });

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

  test('29 command-and-page-only config replies cannot complete startup', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var configRequestCount = 0;
    final peerSubscription = peer.listen((bytes) {
      for (final frame in decoder.add(bytes)) {
        if (frame[5] == 0x27) {
          configRequestCount++;
          if (configRequestCount == 1) {
            for (var page = 0; page < 29; page++) {
              peer.add(_response(0x24, [page]));
            }
          }
        } else {
          peer.add(_responseForRequest(frame));
        }
      }
    });

    try {
      await _waitUntil(
        () => !provider.isLoading,
        timeout: const Duration(seconds: 8),
      );
      expect(configRequestCount, 1);
      expect(provider.initProgress, lessThan(1));
      expect(socket.isConnected, isFalse);
      expect(
        provider.connectionStatus,
        'Initialization failed: response timeout',
      );
    } finally {
      provider.dispose();
      socket.dispose();
      await peerSubscription.cancel();
      await peer.close();
      await serverSubscription.cancel();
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

  test('active initialization reconnect cancels stale delayed send', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    final firstAccepted = Completer<void>();
    final secondAccepted = Completer<void>();
    final serverSubscription = server.listen((peer) {
      peers.add(peer);
      if (peers.length == 1) firstAccepted.complete();
      if (peers.length == 2) secondAccepted.complete();
    });
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await firstAccepted.future.timeout(const Duration(seconds: 1));
    final firstPeer = peers[0];
    final firstDecoder = ProtocolFrameDecoder();
    final firstHandshake = Completer<void>();
    final firstSubscription = firstPeer.listen((bytes) {
      for (final frame in firstDecoder.add(bytes)) {
        if (frame[5] == 0x10 && !firstHandshake.isCompleted) {
          firstHandshake.complete();
        }
      }
    });
    await firstHandshake.future.timeout(const Duration(seconds: 1));
    final firstResponseProcessed = Completer<void>();
    void observeFirstResponse() {
      if (provider.initProgress > 0 && !firstResponseProcessed.isCompleted) {
        firstResponseProcessed.complete();
      }
    }
    provider.addListener(observeFirstResponse);
    firstPeer.add(_response(0x10));
    await firstPeer.flush();
    await firstResponseProcessed.future.timeout(const Duration(seconds: 1));

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    final secondPeer = peers[1];
    final secondDecoder = ProtocolFrameDecoder();
    final secondCommands = <int>[];
    final secondDeviceInfo = Completer<void>();
    final secondSubscription = secondPeer.listen((bytes) {
      for (final frame in secondDecoder.add(bytes)) {
        secondCommands.add(frame[5]);
        if (frame[5] == 0x13 && !secondDeviceInfo.isCompleted) {
          secondDeviceInfo.complete();
        }
      }
    });

    await _waitUntil(() => secondCommands.contains(0x10));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(secondCommands, [0x10]);
    expect(provider.isLoading, isTrue);

    secondPeer.add(_response(0x10));
    await secondPeer.flush();
    await secondDeviceInfo.future.timeout(const Duration(seconds: 1));

    provider.removeListener(observeFirstResponse);
    await provider.disconnect();
    provider.dispose();
    socket.dispose();
    await firstSubscription.cancel();
    await secondSubscription.cancel();
    for (final peer in peers) {
      await peer.close();
    }
    await serverSubscription.cancel();
    await server.close();
  });

  test('preset peer close aborts without restarting keepalive', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService();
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

  test('active preset reconnect cancels stale delayed preset send', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peers = <Socket>[];
    final firstAccepted = Completer<void>();
    final secondAccepted = Completer<void>();
    final serverSubscription = server.listen((peer) {
      peers.add(peer);
      if (peers.length == 1) firstAccepted.complete();
      if (peers.length == 2) secondAccepted.complete();
    });
    final socket = SocketService();
    final provider = ConnectionProvider(socket, ProtocolService());

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await firstAccepted.future.timeout(const Duration(seconds: 1));
    final firstPeer = peers[0];
    final firstDecoder = ProtocolFrameDecoder();
    var holdPresetResponse = false;
    final presetRequest = Completer<void>();
    final firstSubscription = firstPeer.listen((bytes) {
      for (final frame in firstDecoder.add(bytes)) {
        if (holdPresetResponse && frame[5] == 0x20) {
          if (!presetRequest.isCompleted) presetRequest.complete();
          continue;
        }
        firstPeer.add(_responseForRequest(frame));
      }
    });

    await _waitUntil(
      () => provider.isSocketConnected && !provider.isLoading,
      timeout: const Duration(seconds: 12),
    );
    holdPresetResponse = true;
    provider.loadPreset(0);
    await presetRequest.future.timeout(const Duration(seconds: 2));
    final presetResponseProcessed = Completer<void>();
    void observePresetResponse() {
      final log = provider.exportDebugLogText(includeTimestamps: false);
      if (log.contains('Preset load response') &&
          !presetResponseProcessed.isCompleted) {
        presetResponseProcessed.complete();
      }
    }
    provider.addListener(observePresetResponse);
    firstPeer.add(_response(0x01));
    await firstPeer.flush();
    await presetResponseProcessed.future.timeout(const Duration(seconds: 1));

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    await secondAccepted.future.timeout(const Duration(seconds: 1));
    final secondPeer = peers[1];
    final secondDecoder = ProtocolFrameDecoder();
    final secondCommands = <int>[];
    final secondSubscription = secondPeer.listen((bytes) {
      for (final frame in secondDecoder.add(bytes)) {
        secondCommands.add(frame[5]);
      }
    });
    await _waitUntil(() => secondCommands.contains(0x10));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(secondCommands, [0x10]);
    expect(provider.isLoading, isTrue);

    provider.removeListener(observePresetResponse);
    await provider.disconnect();
    provider.dispose();
    socket.dispose();
    await firstSubscription.cancel();
    await secondSubscription.cancel();
    for (final peer in peers) {
      await peer.close();
    }
    await serverSubscription.cancel();
    await server.close();
  });

  test('pending queued gain makes preset load fail closed', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final accepted = Completer<Socket>();
    final serverSubscription = server.listen(accepted.complete);
    final socket = SocketService();
    final protocol = ProtocolService();
    final provider = ConnectionProvider(socket, protocol);

    await provider.connect(InternetAddress.loopbackIPv4.address, server.port);
    final peer = await accepted.future;
    final decoder = ProtocolFrameDecoder();
    var holdGainResponse = false;
    var presetRequestCount = 0;
    final gainRequest = Completer<void>();
    final peerSubscription = peer.listen(
      (bytes) {
        for (final frame in decoder.add(bytes)) {
          if (frame[5] == 0x20) presetRequestCount++;
          if (holdGainResponse && frame[5] == 0x34) {
            if (!gainRequest.isCompleted) gainRequest.complete();
            continue;
          }
          peer.add(_responseForRequest(frame));
        }
      },
      onError: (_) {},
    );

    await _waitUntil(
      () => provider.isSocketConnected && !provider.isLoading,
      timeout: const Duration(seconds: 12),
    );
    holdGainResponse = true;
    socket.enqueue(protocol.buildGainCommand('In A', 0.0));
    await gainRequest.future.timeout(const Duration(seconds: 1));

    provider.loadPreset(0);
    expect(socket.isConnected, isFalse);
    expect(provider.isLoading, isFalse);
    expect(presetRequestCount, 0);
    expect(
      provider.exportDebugLogText(includeTimestamps: false),
      contains('pending DSP work; reconnect required'),
    );
    try {
      peer.add(_response(0x01));
      await peer.flush();
    } on Object {
      // The pending gain window has already failed closed.
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(presetRequestCount, 0);

    provider.dispose();
    socket.dispose();
    await peerSubscription.cancel();
    await peer.close();
    await serverSubscription.cancel();
    await server.close();
  });

  test('queued guarded control makes preset load require reconnect', () async {
    await _expectQueuedGuardBlocksPreset(save: false);
  });

  test('queued guarded control makes preset save require reconnect', () async {
    await _expectQueuedGuardBlocksPreset(save: true);
  });
}
