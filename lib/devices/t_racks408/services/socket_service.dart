// Socket Service for TCP Communication
//
// Handles all TCP socket operations including connection, disconnection,
// sending commands, receiving data, and a command queue with keepalive.

import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'protocol_frame_decoder.dart';

class SocketService extends ChangeNotifier {
  Socket? _socket;
  StreamSubscription<List<int>>? _socketSubscription;
  bool _isConnected = false;

  // Stream controller for incoming data
  final _dataController = StreamController<List<int>>.broadcast();
  final ProtocolFrameDecoder _frameDecoder = ProtocolFrameDecoder();

  // Connection info
  String _host = '';
  int _port = 0;

  // Packet counters
  int _packetsSent = 0;
  int _packetsReceived = 0;

  // Command queue
  final List<List<int>> _commandQueue = [];
  _ResponseWindow? _responseWindow;
  Timer? _queueTimer;
  Timer? _responseTimeout;
  List<int>? _keepaliveCommand;

  // Refresh interval (keepalive polling rate)
  int _refreshIntervalMs = 300;

  // Getters
  bool get isConnected => _isConnected;
  String get host => _host;
  int get port => _port;
  int get packetsSent => _packetsSent;
  int get packetsReceived => _packetsReceived;
  int get refreshIntervalMs => _refreshIntervalMs;
  Stream<List<int>> get dataStream => _dataController.stream;

  /// Update the refresh interval (keepalive polling rate) in milliseconds.
  void setRefreshInterval(int ms) {
    _refreshIntervalMs = ms.clamp(5, 300);
    if (_keepaliveCommand != null) {
      _resetKeepaliveTimer();
    }
    notifyListeners();
  }

  /// Connect to TCP server
  Future<void> connect(String host, int port) async {
    try {
      // Close existing connection if any
      await disconnect();

      _socket = await Socket.connect(host, port);
      _host = host;
      _port = port;
      _isConnected = true;
      _packetsSent = 0;
      _packetsReceived = 0;
      _frameDecoder.reset();

      // Listen for incoming data
      _socketSubscription = _socket!.listen(
        (data) {
          if (data.isNotEmpty) {
            final frames = _frameDecoder.add(data);
            final windowAtBatchStart = _responseWindow;
            var batchMatchedExpected = false;

            for (final frame in frames) {
              _packetsReceived++;
              _dataController.add(frame);
              final expected = windowAtBatchStart?.expectedCommand;
              if (expected != null &&
                  protocolResponseMatches(expected, frame)) {
                batchMatchedExpected = true;
              }
            }

            // Every frame decoded from this TCP callback belongs to the
            // response window that existed when the callback began. Advance
            // the queue only after the whole batch is classified, so a stale
            // later ACK cannot acknowledge a command sent mid-batch.
            if (batchMatchedExpected &&
                identical(_responseWindow, windowAtBatchStart)) {
              // Complete frames from this callback were already delivered.
              // Any incomplete decoder residue necessarily predates the next
              // command, so it cannot be that command's response. Drop it
              // before opening the next response window.
              _frameDecoder.reset();
              _responseWindow = null;
              _responseTimeout?.cancel();
              _responseTimeout = null;
              _trySendNext();
            }
          }
        },
        onError: (error) {
          debugPrint('Socket error: $error');
          unawaited(disconnect());
        },
        onDone: () {
          debugPrint('Socket connection closed');
          unawaited(disconnect());
        },
      );

      notifyListeners();
    } catch (e) {
      _isConnected = false;
      notifyListeners();
      rethrow;
    }
  }

  /// Disconnect from server
  Future<void> disconnect() async {
    final detached = _detachTransport();
    notifyListeners();
    await _closeDetachedTransport(detached);
  }

  /// Synchronously close every response window and detach socket callbacks.
  ///
  /// This is deliberately separate from the asynchronous close so timeout
  /// handling can record its causal failure before disconnect listeners run.
  _DetachedTransport _detachTransport() {
    stopQueue();
    _isConnected = false;
    _host = '';
    _port = 0;
    _frameDecoder.reset();
    final detached = _DetachedTransport(_socketSubscription, _socket);
    _socketSubscription = null;
    _socket = null;
    return detached;
  }

  Future<void> _closeDetachedTransport(_DetachedTransport detached) async {
    await detached.subscription?.cancel();
    await detached.socket?.close();
  }

  /// Send one direct command and wait for its correlated response.
  ///
  /// Startup and preset/config sequences use this outside the queue. They
  /// still require the same bounded recovery window as queued reads.
  void send(List<int> command, {VoidCallback? onTimeout}) {
    if (_socket == null || !_isConnected) {
      throw StateError('Socket is not connected');
    }
    _sendAwaitedCommand(
      command,
      resetKeepaliveCadence: false,
      onTimeout: onTimeout,
    );
  }

  /// Enqueue a single command and send immediately if possible
  void enqueue(List<int> command) {
    _commandQueue.add(command);
    _trySendNext();
  }

  /// Enqueue multiple commands and send immediately if possible
  void enqueueAll(List<List<int>> commands) {
    _commandQueue.addAll(commands);
    _trySendNext();
  }

  /// Clear all pending commands from the queue
  void clearQueue() {
    _commandQueue.clear();
  }

  /// Start the command queue with keepalive
  void startQueue(List<int> keepaliveCommand) {
    stopQueue();
    _keepaliveCommand = keepaliveCommand;
    _resetKeepaliveTimer();
  }

  /// Stop the command queue
  void stopQueue() {
    _queueTimer?.cancel();
    _queueTimer = null;
    _responseTimeout?.cancel();
    _responseTimeout = null;
    _commandQueue.clear();
    _responseWindow = null;
    _keepaliveCommand = null;
    // Stopping the queue explicitly abandons any partial awaited reply. Clear
    // it before a subsequent direct preset/load/save request can begin.
    _frameDecoder.reset();
  }

  /// Reset the keepalive timer (called after sending a command or receiving data)
  void _resetKeepaliveTimer() {
    _queueTimer?.cancel();
    if (_keepaliveCommand == null) return;
    _queueTimer = Timer.periodic(Duration(milliseconds: _refreshIntervalMs), (_) {
      _sendKeepalive();
    });
  }

  /// Send keepalive if queue is empty and not awaiting response
  void _sendKeepalive() {
    if (!_isConnected || _socket == null) return;
    if (_responseWindow != null) return;
    if (_commandQueue.isNotEmpty) return;
    if (_keepaliveCommand == null) return;

    try {
      _sendAwaitedCommand(_keepaliveCommand!, resetKeepaliveCadence: false);
    } catch (e) {
      debugPrint('Keepalive send failed: $e');
      stopQueue();
    }
  }

  /// Try to send the next queued command immediately
  void _trySendNext() {
    if (!_isConnected || _socket == null) return;
    if (_responseWindow != null) return;
    if (_commandQueue.isEmpty) return;

    try {
      final command = _commandQueue.removeAt(0);
      _sendAwaitedCommand(command, resetKeepaliveCadence: true);
    } catch (e) {
      debugPrint('Queue send failed: $e');
      stopQueue();
    }
  }

  void _sendAwaitedCommand(
    List<int> command, {
    required bool resetKeepaliveCadence,
    VoidCallback? onTimeout,
  }) {
    if (_responseWindow != null) {
      throw StateError('A DSP response is already pending');
    }
    // An idle partial unsolicited frame predates this request and cannot be
    // its response. Every new response window starts with a clean decoder.
    _frameDecoder.reset();
    _socket!.add(command);
    _packetsSent++;
    final window = _ResponseWindow(
      command.length > 5 ? expectedResponseCommand(command[5]) : null,
      onTimeout,
    );
    _responseWindow = window;
    if (resetKeepaliveCadence) _resetKeepaliveTimer();

    // Both queued commands and periodic meter reads use one correlated
    // response window. This suppresses overlapping keepalives and gives a
    // false incomplete response the same explicit recovery boundary.
    _responseTimeout?.cancel();
    _responseTimeout = Timer(const Duration(milliseconds: 500), () {
      _responseTimeout = null;
      if (identical(_responseWindow, window)) {
        debugPrint(
          'Response timeout — resetting decoder and awaitingResponse',
        );
        // The awaited response is abandoned at this explicit timeout. It is
        // now safe to discard any incomplete declared frame; doing so during
        // normal stream decoding could mistake payload bytes for a frame.
        final timeoutCallback = window.onTimeout;
        // A timed-out state-changing or read command has an uncertain result.
        // Abort every queued command and polling path; never advance to the
        // next command on this connection. Invalidate and detach the
        // transport synchronously before the callback, but notify disconnect
        // listeners only after the callback records the causal timeout.
        final detached = _detachTransport();
        try {
          timeoutCallback?.call();
        } finally {
          notifyListeners();
          unawaited(_closeDetachedTransport(detached));
        }
      }
    });
  }

  @override
  void dispose() {
    stopQueue();
    disconnect();
    _dataController.close();
    super.dispose();
  }
}

class _DetachedTransport {
  const _DetachedTransport(this.subscription, this.socket);

  final StreamSubscription<List<int>>? subscription;
  final Socket? socket;
}

class _ResponseWindow {
  const _ResponseWindow(this.expectedCommand, this.onTimeout);

  final int? expectedCommand;
  final VoidCallback? onTimeout;
}
