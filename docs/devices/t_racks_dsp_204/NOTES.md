# DSP 204 support notes

Date: 2026-06-04

Updated: 2026-12-28

## Hardware-verified baseline

The following read path was verified over USB HID against a physical DSP 204
running `DSP204 V0104P` (USB VID:PID `0168:0821`):

- framing: `10 02 src dst len payload 10 03 xor`;
- login `0x10`, logout `0x11`, ping/ack `0x12`;
- full device/version string `0x13`;
- active preset `0x14`: `0=F00`, `1..20=U01..U20`;
- 20-slot preset occupancy `0x22`;
- preset name `0x29`, valid slots `0..19` only;
- runtime/front-panel lock status `0x2c` (six data bytes, not a preset count);
- configuration request `0x27` / response `0x24`, valid pages `0..14` only;
- pages `0..13` contain 50 data bytes and page `14` contains 24, for a
  724-byte **wire response snapshot**;
- meter/status command `0x40`: twelve three-byte meter records and a two-byte
  status word, normally polled about every 300 ms by the official editor.

Meter records 0/1 are Input A/B and records 4..7 are Output 1..4. Records 2/3
and 8..11 are likely dynamics meters, but those meanings remain provisional.
The final status word has two observed output flag banks at bits 0..3 and
8..11; individual meanings still need isolated captures.

The meter layout is not sequential channel order: Input A/B use records 0/1
and Output 1..4 use records 4..7. A DSP 204 profile must map those records
explicitly. Treating records 2/3 as outputs would display dynamics data under
the wrong labels.

## EEPROM, lock and Ethernet evidence

A bounded read-only sweep of F00, U01..U20 and the live record established that
the 724-byte wire snapshot is not the complete persistent-record layout:

- bytes `0..713`: persistent configuration (714 bytes);
- bytes `714..723`: transient/runtime portion returned on the wire;
- bytes `724..749`: EEPROM-only spare or stale tail (26 bytes).

No invariant six-byte identity appeared in the tails of all 21 stored records.
Most unused tails are `FF`, while U01 and the live record contain isolated
residue. This rules out treating an arbitrary six-byte `FF` run as a MAC
address. The observed Ethernet source remains the invalid
`FF:FF:FF:FF:FF:FF`, so the leading hypothesis is separate Ethernet-module
NVRAM/provisioning rather than the main DSP preset EEPROM. VLAN, gateway, DHCP
and address reservations cannot make that source identity valid.

Read-only login, status and page reads work with no user password configured.
A guarded physical cycle using the documented default `1234` locked and then
unlocked the front panel, after preauthentication and final reconnect checks.
PTS stayed disabled with its count unchanged. The unit finished unlocked. This
proves the ordinary lock path only; it does not authorize EEPROM, PTS, preset
or parameter writes in this project.

Safety boundaries are strict: never request preset slot 20 or later, and never
request configuration page 15 or later. Firmware analysis shows those values
do not enter the same bounded read handlers. No DSP 408 configuration layout or
write command is assumed to be valid for the DSP 204.

The software boundary now enforces that policy as well: every public parameter
and preset-write builder rejects the DSP 204 profile while
`controlWritesValidated` is false. Read requests remain available for the
future USB/Web bridge. This is a decode-only protocol profile, not a claim of a
working live DSP 204 UI.

Read-response correlation checks the device-to-host endpoints, checksum,
known reply shape and opcode. Configuration (`0x24`) and preset-name (`0x29`)
replies must also echo the requested page or slot. A configuration reply must
contain at least one data byte after its page; a bare command/page response is
truncated and cannot advance startup. Generic `0x01` write ACKs
contain no request identifier. Consecutive generic writes therefore use a
named 500 ms quiescence period tied to the existing response timeout; duplicate
ACKs in the same batch or during that period fail closed and require reconnect.
An ACK delayed beyond that boundary is not distinguishable on the wire from a
fresh ACK. This is an explicit protocol limitation, not absolute correlation.
Delayed gain/GEQ/PEQ UI writes are also session-epoch scoped and discarded on
disconnect/reconnect, and commands cannot be queued while offline.
Preset load/save also refuses to start if any control remains queued; the
transport fails closed and requires reconnect/resynchronization instead of
silently dropping that control. Debounced gain updates replace only older gain
writes for the same channel and preserve unrelated queued controls.

## Online-first plan

1. Make the DSP reachable through its working USB connection and a local
   HTTP/WebSocket bridge. This is independent of the cabinet's faulty Ethernet
   identity and is the first acceptance target.
2. Expose device info, active preset, occupancy, runtime state, bounded config
   snapshots and meters as read-only diagnostics.
3. Diagnose native Ethernet separately. The observed all-`FF` MAC address is
   invalid for normal unicast operation; router configuration cannot turn it
   into a valid source MAC. Do not patch or flash firmware until the origin and
   storage of the identity are proven and a recovery path exists.
4. Add parameter writes only after isolated DSP 204 captures and reversible
   hardware validation. ADAM Controller integration is explicitly deferred.

## Etat du projet

- Projet Flutter multi-plateforme clone depuis `Aeternitaas/dsp-408-ui`.
- Application cible actuelle: t.racks DSP 408, interface TCP locale, port par defaut `9761`.
- Fonctionnel declare dans le README: presets, gain/mute/meters, matrix, GEQ; PEQ/RTA en developpement.
- Validation locale effectuee avec Flutter desktop Windows.

## Findings principaux

### 1. Compatibilite DSP 204 non parametree

Le modele DSP 408 est code en dur dans la structure, les labels, le protocole, les widgets et le parsing. Le DSP 204 ne pourra pas etre supporte proprement par quelques remplacements de texte.

Points visibles:

- `lib/main.dart`: titre `DSP408 Controller`.
- `lib/devices/t_racks408/*`: tout le device est nomme et organise autour du 408.
- `DeviceProvider`: 4 entrees, 8 sorties, 12 meters.
- `GainTab`, `MatrixTab`, `PeqTab`: listes de canaux ecrites en dur.
- `ProtocolService`: maps de canaux `In A..D`, `Out 1..8`.
- `ChannelConfigParser`: recherche des noms `InA..InD`, `Out1..Out8`, offsets et dernier canal `Out 8`.

### 2. Parsing des dumps fragile

Le parser reconstruit 29 chunks `0x00..0x1C` et deduit des offsets a partir de la structure observee pour le 408. Si le 204 emet moins de canaux, moins de chunks, ou des offsets differents, l'initialisation peut rester incomplete ou appliquer des valeurs incorrectes.

### 3. Sequence d'initialisation specifique 408

La sequence lit 20 presets, 29 chunks de configuration, puis lance les keepalive. Pour le 204, il faut confirmer au minimum:

- nombre de presets;
- commandes handshake/device info/preset/config;
- nombre et taille des chunks;
- format de la reponse keepalive/meters;
- index de canaux et bitmasks matrix.

### 4. Tests Flutter

Le test widget par defaut a ete remplace par un smoke test adapte a l'application DSP.

### 5. Commandes parfois generables, parfois hard-codees

Le checksum est calcule pour certaines commandes, mais d'autres listes sont ecrites integralement. Pour ajouter un modele, il vaut mieux centraliser la generation des commandes au lieu de dupliquer des tableaux d'octets.

## Strategie recommandee pour le DSP 204

1. Introduire une definition de modele:
   - nom affichable;
   - entrees/sorties;
   - index protocole des canaux;
   - nombre de meters;
   - nombre de presets;
   - nombre de chunks config;
   - capacites: GEQ, PEQ, matrix, RTA.

2. Remplacer les listes de canaux hard-codees par cette definition dans:
   - `DeviceProvider`;
   - `GainTab`;
   - `MatrixTab`;
   - `PeqTab`;
   - `ProtocolService`;
   - `ConnectionProvider` debug decode.

3. Separer le protocole de l'UI:
   - `DeviceModel`;
   - `DeviceProtocolProfile`;
   - un parser de config par profil.

4. Capturer les commandes d'ecriture DSP 204 restantes:
   - lancer le logiciel officiel Thomann;
   - capturer handshake, lecture presets, dump config, keepalive, commandes gain/mute/matrix;
   - comparer avec les scripts PCAP presents dans le depot.

5. Ajouter une selection de modele dans l'UI:
   - `DSP 408`;
   - `DSP 204`;
   - profil par defaut `DSP 408` pour conserver le comportement actuel.

## Validation

```powershell
flutter pub get
flutter analyze
flutter test
flutter run -d windows
```

## Conclusion

Le projet est une bonne base pour piloter le DSP 408, mais le support DSP 204 demande une vraie couche d'abstraction modele/protocole. Le chemin de lecture est maintenant confirme; la prochaine etape est un pont USB/Web en lecture seule. Les commandes 408 ne doivent jamais etre envoyees a un 204 sans validation specifique.
