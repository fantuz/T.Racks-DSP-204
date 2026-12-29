// Socket Service for TCP Communication
//
// Handles all TCP socket operations including connection, disconnection,
// sending commands, receiving data, and a command queue with keepalive.

import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'protocol_frame_decoder.dart';

class SocketService extends ChangeNotifier {
  static const responseTimeout = Duration(milliseconds: 500);

  /// Bounded quiet period after a generic `0x01` ACK.
  ///
  /// The protocol carries no request discriminator in that ACK. This guard is
  /// tied to the established response timeout and catches duplicates within
  /// that window; an ACK emitted after the guard is not wire-distinguishable
  /// from the next generic reply and remains an explicit protocol limitation.
  static const genericAckQuiescence = responseTimeout;

  Socket? _socket;
  StreamSubscription<List<int>>? _socketSubscription;
  bool _isConnected = false;
  bool _isConnecting = false;
  int _sessionEpoch = 0;

  // Stream controller for incoming data
  final _dataController = StreamController<List<int>>.broadcast();
  final _sessionDataController =
      StreamController<SocketDataFrame>.broadcast();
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
  Timer? _genericAckQuiescenceTimer;
  _DeferredCommand? _deferredDirectCommand;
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
  int get sessionEpoch => _sessionEpoch;
  Stream<List<int>> get dataStream => _dataController.stream;
  Stream<SocketDataFrame> get sessionDataStream => _sessionDataController.stream;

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
    if (_isConnecting || _isConnected || _socket != null) {
      throw StateError('Socket connection is already active or pending');
    }
    _clearQueueState();
    _isConnecting = true;
    final connectEpoch = ++_sessionEpoch;
    try {
      final socket = await openSocket(host, port);
      if (connectEpoch != _sessionEpoch) {
        await socket.close();
        throw StateError('Socket connection attempt was cancelled');
      }
      _socket = socket;
      _host = host;
      _port = port;
      _isConnected = true;
      _packetsSent = 0;
      _packetsReceived = 0;
      _frameDecoder.reset();

      // Listen for incoming data
      _socketSubscription = _socket!.listen(
        (data) {
          if (connectEpoch != _sessionEpoch) return;
          if (data.isNotEmpty) {
            final frames = _frameDecoder.add(data);
            final windowAtBatchStart = _responseWindow;
            var batchMatchCount = 0;

            if (_genericAckQuiescenceTimer != null &&
                frames.any((frame) => protocolResponseMatches(0x01, frame))) {
              _failClosedAfterProtocolAmbiguity(
                'Delayed generic ACK arrived during quiescence',
              );
              return;
            }

            for (final frame in frames) {
              _packetsReceived++;
              _dataController.add(frame);
              _sessionDataController.add(SocketDataFrame(connectEpoch, frame));
              if (windowAtBatchStart?.matcher.matches(frame) ?? false) {
                batchMatchCount++;
              }
            }

            // Every frame decoded from this TCP callback belongs to the
            // response window that existed when the callback began. Advance
            // the queue only after the whole batch is classified, so a stale
            // later ACK cannot acknowledge a command sent mid-batch.
            if (batchMatchCount > 0 &&
                identical(_responseWindow, windowAtBatchStart)) {
              if (windowAtBatchStart!.matcher.expectsGenericAck &&
                  batchMatchCount > 1) {
                _failClosedAfterProtocolAmbiguity(
                  'Multiple generic ACKs arrived in one response batch',
                );
                return;
              }
              // Complete frames from this callback were already delivered.
              // Any incomplete decoder residue necessarily predates the next
              // command, so it cannot be that command's response. Drop it
              // before opening the next response window.
              _frameDecoder.reset();
              _responseWindow = null;
              _responseTimeout?.cancel();
              _responseTimeout = null;
              if (windowAtBatchStart.matcher.expectsGenericAck) {
                _startGenericAckQuiescence();
              }
              _tryResumeSending();
            }
          }
        },
        onError: (error) {
          if (connectEpoch != _sessionEpoch) return;
          debugPrint('Socket error: $error');
          unawaited(disconnect());
        },
        onDone: () {
          if (connectEpoch != _sessionEpoch) return;
          debugPrint('Socket connection closed');
          unawaited(disconnect());
        },
      );

      notifyListeners();
    } catch (e) {
      if (connectEpoch == _sessionEpoch) {
        _isConnected = false;
        notifyListeners();
      }
      rethrow;
    } finally {
      _isConnecting = false;
    }
  }

  @protected
  Future<Socket> openSocket(String host, int port) => Socket.connect(host, port);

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
    _sessionEpoch++;
    _clearQueueState();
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

  void _clearQueueState() {
    _queueTimer?.cancel();
    _queueTimer = null;
    _responseTimeout?.cancel();
    _responseTimeout = null;
    _genericAckQuiescenceTimer?.cancel();
    _genericAckQuiescenceTimer = null;
    _deferredDirectCommand = null;
    _commandQueue.clear();
    _responseWindow = null;
    _keepaliveCommand = null;
    _frameDecoder.reset();
  }

  /// Send one direct command and wait for its correlated response.
  ///
  /// Startup and preset/config sequences use this outside the queue. They
  /// still require the same bounded recovery window as queued reads.
  void send(List<int> command, {VoidCallback? onTimeout}) {
    if (_socket == null || !_isConnected) {
      throw StateError('Socket is not connected');
    }
    if (_responseWindow != null || _deferredDirectCommand != null) {
      throw StateError('A DSP response is already pending');
    }
    final matcher = ProtocolResponseMatcher.forRequest(command);
    if (matcher.expectsGenericAck && _genericAckQuiescenceTimer != null) {
      _deferredDirectCommand = _DeferredCommand(command, matcher, onTimeout);
      return;
    }
    _sendAwaitedCommand(command, matcher: matcher, onTimeout: onTimeout);
  }

  /// Enqueue a single command and send immediately if possible
  bool enqueue(List<int> command) {
    if (!_isConnected || _socket == null) return false;
    _commandQueue.add(command);
    _trySendNext();
    return true;
  }

  /// Enqueue multiple commands and send immediately if possible
  bool enqueueAll(List<List<int>> commands) {
    if (!_isConnected || _socket == null) return false;
    _commandQueue.addAll(commands);
    _trySendNext();
    return true;
  }

  /// Replace queued commands selected by [matches] without disturbing any
  /// unrelated command or the response already in flight.
  ///
  /// This is used by debounced controls whose latest value supersedes older
  /// queued values for the same parameter. It deliberately does not perform a
  /// global queue clear.
  bool replaceQueuedWhere(
    bool Function(List<int> command) matches,
    List<List<int>> replacements,
  ) {
    if (!_isConnected || _socket == null) return false;
    _commandQueue.removeWhere(matches);
    _commandQueue.addAll(replacements);
    _trySendNext();
    return true;
  }

  /// Clear all pending commands from the queue
  void clearQueue() {
    _commandQueue.clear();
  }

  /// Start the command queue with keepalive
  bool startQueue(List<int> keepaliveCommand) {
    if (_responseWindow != null ||
        _deferredDirectCommand != null ||
        _commandQueue.isNotEmpty) {
      return false;
    }
    _queueTimer?.cancel();
    _keepaliveCommand = keepaliveCommand;
    _resetKeepaliveTimer();
    return true;
  }

  /// Stop the command queue
  ///
  /// Returns false after failing closed when a response, deferred request or
  /// queued command is still pending. A direct preset/load/save operation must
  /// reconnect rather than reuse that ambiguous TCP session or silently drop
  /// queued work.
  bool stopQueue() {
    if ((_responseWindow != null ||
            _deferredDirectCommand != null ||
            _commandQueue.isNotEmpty) &&
        _isConnected) {
      final detached = _detachTransport();
      notifyListeners();
      unawaited(_closeDetachedTransport(detached));
      return false;
    }
    _queueTimer?.cancel();
    _queueTimer = null;
    _keepaliveCommand = null;
    _frameDecoder.reset();
    // A completed generic ACK can still be in its bounded quiescence period.
    // Preserve that guard: a subsequent direct generic preset command will be
    // deferred until it expires instead of cancelling the safety boundary.
    return true;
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
    if (_deferredDirectCommand != null) return;
    if (_commandQueue.isNotEmpty) return;
    if (_keepaliveCommand == null) return;

    try {
      _sendAwaitedCommand(_keepaliveCommand!, resetKeepaliveCadence: false);
    } catch (e) {
      _failClosedAfterSendError('Keepalive', e);
    }
  }

  /// Try to send the next queued command immediately
  void _trySendNext() {
    if (!_isConnected || _socket == null) return;
    if (_responseWindow != null) return;
    if (_deferredDirectCommand != null) return;
    if (_commandQueue.isEmpty) return;

    try {
      final command = _commandQueue.first;
      final matcher = ProtocolResponseMatcher.forRequest(command);
      if (matcher.expectsGenericAck && _genericAckQuiescenceTimer != null) {
        return;
      }
      _commandQueue.removeAt(0);
      _sendAwaitedCommand(
        command,
        matcher: matcher,
        resetKeepaliveCadence: true,
      );
    } catch (e) {
      _failClosedAfterSendError('Queue', e);
    }
  }

  void _failClosedAfterSendError(String source, Object error) {
    debugPrint('$source send failed: $error');
    final detached = _detachTransport();
    notifyListeners();
    unawaited(_closeDetachedTransport(detached));
  }

  void _failClosedAfterProtocolAmbiguity(String reason) {
    debugPrint('Protocol ambiguity: $reason');
    final detached = _detachTransport();
    notifyListeners();
    unawaited(_closeDetachedTransport(detached));
  }

  void _startGenericAckQuiescence() {
    _genericAckQuiescenceTimer?.cancel();
    _genericAckQuiescenceTimer = Timer(
      genericAckQuiescence,
      () {
        _genericAckQuiescenceTimer = null;
        _tryResumeSending();
      },
    );
  }

  void _tryResumeSending() {
    if (!_isConnected || _socket == null || _responseWindow != null) return;
    final deferred = _deferredDirectCommand;
    if (deferred != null) {
      if (deferred.matcher.expectsGenericAck &&
          _genericAckQuiescenceTimer != null) {
        return;
      }
      _deferredDirectCommand = null;
      try {
        _sendAwaitedCommand(
          deferred.command,
          matcher: deferred.matcher,
          onTimeout: deferred.onTimeout,
        );
      } catch (error) {
        _failClosedAfterSendError('Deferred direct', error);
      }
      return;
    }
    _trySendNext();
  }

  @protected
  void addToSocket(List<int> command) {
    _socket!.add(command);
  }

  void _sendAwaitedCommand(
    List<int> command, {
    ProtocolResponseMatcher? matcher,
    bool resetKeepaliveCadence = false,
    VoidCallback? onTimeout,
  }) {
    if (_responseWindow != null) {
      throw StateError('A DSP response is already pending');
    }
    // An idle partial unsolicited frame predates this request and cannot be
    // its response. Every new response window starts with a clean decoder.
    _frameDecoder.reset();
    final responseMatcher = matcher ?? ProtocolResponseMatcher.forRequest(command);
    if (responseMatcher.expectsGenericAck &&
        _genericAckQuiescenceTimer != null) {
      throw StateError('Generic ACK quiescence is still active');
    }
    addToSocket(command);
    _packetsSent++;
    final window = _ResponseWindow(
      responseMatcher,
      onTimeout,
    );
    _responseWindow = window;
    if (resetKeepaliveCadence) _resetKeepaliveTimer();

    // Both queued commands and periodic meter reads use one correlated
    // response window. This suppresses overlapping keepalives and gives a
    // false incomplete response the same explicit recovery boundary.
    _responseTimeout?.cancel();
    _responseTimeout = Timer(responseTimeout, () {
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
    unawaited(disconnect());
    _dataController.close();
    _sessionDataController.close();
    super.dispose();
  }
}

class SocketDataFrame {
  const SocketDataFrame(this.sessionEpoch, this.data);

  final int sessionEpoch;
  final List<int> data;
}

class _DetachedTransport {
  const _DetachedTransport(this.subscription, this.socket);

  final StreamSubscription<List<int>>? subscription;
  final Socket? socket;
}

class _ResponseWindow {
  const _ResponseWindow(this.matcher, this.onTimeout);

  final ProtocolResponseMatcher matcher;
  final VoidCallback? onTimeout;
}

class _DeferredCommand {
  const _DeferredCommand(this.command, this.matcher, this.onTimeout);

  final List<int> command;
  final ProtocolResponseMatcher matcher;
  final VoidCallback? onTimeout;
}
