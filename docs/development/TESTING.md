# Testing

## Automated checks

Run before pushing:

```powershell
flutter analyze
flutter test
flutter build windows
```

## Internal API compatibility notes

This protocol-hardening branch intentionally changes several internal Dart
interfaces. Consumers must migrate as follows:

- `SocketService.dataStream` emits one complete, checksum-valid protocol frame
  at a time, not arbitrary TCP callback chunks. Session-sensitive consumers
  should use `sessionDataStream`, whose `SocketDataFrame` includes the socket
  session epoch.
- `enqueue`, `enqueueAll`, `startQueue` and `stopQueue` return `bool`; `false`
  means the request was rejected or the transport failed closed. Offline
  enqueue calls do not retain work for a future connection.
- `replaceQueuedWhere` coalesces only explicitly selected queued commands and
  preserves unrelated order. It never replaces the response already in flight.
- `MessageType.currentPreset` / `CurrentPresetMessage` are replaced by
  `activePreset` / `ActivePresetMessage`; `presetCount` /
  `PresetCountMessage` are replaced by `presetOccupancy` /
  `PresetOccupancyMessage`, with `RuntimeStatusMessage` representing `0x2c`.
- `DSPInitializer.markCommandSent` now takes the sent frame and
  `processStartupResponse` takes a complete response frame and returns whether
  it advanced. `SendCommandResult` retains its four values, with
  `notConnected` and send exceptions now treated as defined initialization
  failures instead of implicit progress.

Current protocol tests cover captured commands for:
- gain
- mute
- phase
- matrix routing
- matrix attenuation
- GEQ band
- GEQ bypass
- PEQ/HPF/LPF command shapes
- channel name

DSP 204 safety tests additionally cover:

- the 2x4 profile, 20 preset slots and 15-page/724-byte wire snapshot bounds;
- rejection of preset slot 20+ and configuration page 15+;
- hardware-verified read-only request framing;
- fragmented, coalesced and noisy TCP stream reassembly;
- decoder-level rejection of checksum-invalid frames before state or meter
  consumers, including resynchronisation past complete checksum-invalid
  frames;
- preservation of fragmented outer frames whose payload contains a complete
  checksum-valid frame-shaped subsequence;
- fail-closed awaited-response timeouts: decoder residue, queued commands and
  polling are abandoned, the socket is detached, and recovery requires a new
  connection rather than continuing after an uncertain request;
- correlated keepalive/meter polling with no overlapping request while a reply
  is pending, including fail-closed handling of an incomplete false reply;
- decoder reset when polling is explicitly stopped, before a subsequent direct
  preset/load/save request can receive its response;
- one correlated timeout window for direct startup and preset/config reads,
  including `0x27` request to `0x24` response mapping, unrelated-frame
  rejection, defined initialization/preset failure, peer-close cleanup and
  disconnect cancellation;
- batch-stable response correlation: coalesced stale ACKs are classified
  against the response window present at callback entry and cannot release a
  command sent only after that decoded batch;
- incomplete decoder residue is discarded at every matched response boundary,
  so a stale ACK prefix and delayed suffix cannot cross into the next queued or
  direct response window;
- every new response window also discards idle partial residue, while timeout
  and peer-close tests prove late bytes cannot release queued work, restart
  keepalive or leave startup/preset loading indefinitely active;
- initializer send failures do not mark a command as sent or advance startup;
- stopping polling while any queued response is pending fails closed and
  requires reconnect; a late gain ACK cannot release or precede a direct
  preset request on the abandoned session;
- provider operations and socket callbacks are session-epoch isolated:
  overlapping connects are rejected, reconnect cancels delayed startup/preset
  advances, and stale frames or close callbacks cannot affect the replacement
  socket;
- synchronous socket-add failures in queued writes or keepalive polling detach
  the transport immediately and produce no retry or later traffic;
- checksum/framing validation and response correlation, including generic
  `0x01` ACKs for both startup pings and preset operations;
- request-specific response matching: source/destination, fixed/minimum reply
  shapes, and echoed config-page/preset-slot discriminators; malformed or
  wrong-session replies cannot advance startup or preset work. A config reply
  containing only command plus page is truncated; at least one data byte is
  required;
- bounded generic-ACK isolation: same-batch duplicates and delayed duplicates
  within the named 500 ms response-timeout-derived quiescence period fail
  closed, while consecutive generic writes wait for that boundary. ACKs after
  the boundary remain wire-indistinguishable and are a documented limitation;
- offline queue rejection, empty queues at connect, and session-epoch guards
  for delayed gain, GEQ and PEQ writes across reconnect;
- queue-to-preset transitions never silently discard queued controls: load and
  save fail closed with an explicit reconnect/resynchronization requirement;
- gain debounce removes only older same-channel gain writes and preserves the
  order of unrelated queued phase, mute and other controls;
- stale asynchronous disconnect completions cannot overwrite a replacement
  connection, including overlapping disconnect calls;
- the DSP204 decode-only flag rejects every public parameter and preset-write
  builder while leaving read-only diagnostics available; the DSP408
  `ConnectionProvider` also rejects DSP204 Load/Save before queue or loading
  state changes, so injecting a DSP204 protocol service cannot bypass that
  boundary;
- explicit DSP204 meter mapping from records 0/1 and 4..7 to its six visible
  input/output channels, without exposing the provisional dynamics records or
  consuming a short frame's `10 03` footer as meter bytes;
- malformed matrix-gain snapshot values preserve the previous valid value;
- correct labels for active preset (`0x14`), occupancy (`0x22`) and
  runtime/lock status (`0x2c`).

These tests do not prove USB or native Ethernet availability. Until a transport
is connected and hardware-validated, DSP 204 parameter writes remain disabled.

The separate physical evidence distinguishes a 724-byte wire snapshot from
714 persistent bytes, 10 runtime bytes and a 26-byte EEPROM-only tail. Those
measurements document bounds; they do not qualify a write path.

## Hardware checks

Hardware validation must be done with the Windows build, not Flutter Web, because Web cannot open the raw TCP socket used by the DSP.

Recommended smoke test against a DSP408:
1. Connect to the DSP IP on port `9761`.
2. Verify presets load.
3. Toggle phase on InA and Out1.
4. Change matrix attenuation Out1/InA.
5. Toggle GEQ bypass.
6. Rename InA with an 8-character name, then restore it.
