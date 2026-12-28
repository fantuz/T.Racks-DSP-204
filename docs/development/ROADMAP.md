# Roadmap

## DSP408

Highest value remaining work:
- Add real Gate UI and command builders.
- Add real Compressor UI and command builders.
- Add real Limiter UI and command builders.
- Add real Delay UI and command builders.
- Finish HPF/LPF bypass semantics with targeted captures.
- Isolate Link and Copy with smaller captures.

## DSP204 — online-first

The shipped Flutter runtime remains DSP408-only. These completed items are
protocol foundations; issue #1 remains open until the USB/Web transport makes a
real DSP 204 reachable online.

- [x] Record a bounded 2x4 hardware profile and read-only command set.
- [x] Reassemble fragmented/coalesced protocol frames before decoding them.
- [x] Reject checksum-invalid frames and map non-contiguous DSP204 meters.
- [ ] Connect the Windows USB HID transport to a local HTTP/WebSocket bridge.
- [ ] Show device info, active preset, occupancy, runtime state, snapshot and
  meters without enabling control writes.
- [ ] Diagnose the invalid all-`FF` Ethernet identity without flashing firmware.
- [ ] Capture and validate each control write independently before enabling it.

## DSP206

Before coding support:
- Capture connection and config dump.
- Confirm channel indexes.
- Confirm config chunk count.
- Confirm PEQ band counts for inputs and outputs.
- Re-run the focused gain/mute/phase/matrix/GEQ/PEQ/dynamics/delay scenarios.
