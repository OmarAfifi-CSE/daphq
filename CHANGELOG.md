# Changelog

Complete version history of **Daphq**, covering every release from **v1.0.0** through **v3.3.0**, verified directly against the codebase changes in each release.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and uses [Semantic Versioning](https://semver.org/).

---

## [3.3.0] (`3.3.0+13`)

Dedicated Background Isolate Data Engine, pinned multi-stream TLS 1.3 data-plane, and zero-copy instant Android file picking/sharing release over `v3.2.0`: moves all multi-stream disk I/O, framing, buffer pooling, and parallel socket pumping off the Flutter UI thread for locked 60/120 FPS responsiveness and **3.2× faster encrypted LAN throughput**, adds pinned `tlsDataPort` with zero-split-brain fallback and 100% backward compatibility with `v3.1.x`/`v3.2.x`, eliminates multi-GB Android cache-copy delays when picking or sharing local files, hardens every concurrency and LAN DoS edge case across three independent adversarial Refutation Gate rounds, upgrades Flutter/packages to `Flutter 3.50.4` / `Dart 3.14.4`, and expands automated coverage to **236 passing tests**.

### Added

* **Zero-Copy Instant Android File Picking & Sharing (`AndroidUriPathResolver.kt`, `NativeFilePickerHandler.kt`, `NativeShareHandler.kt`, `android_native_file_picker.dart`):**
  * Added a 5-point verified zero-copy URI resolver (`file://`, `DocumentsContract`, `MediaStore`, Android 13–16 Photo Picker with real disk filename recovery, and kernel `/proc/self/fd` readlink with Work Profile & SD-card normalization) so picking or sharing multi-GB local files on Android stages instantaneously (`~1–2 ms`) without duplicating gigabytes into app cache or showing `"Processing files..."`.
  * Preserves automatic `1 MB`-buffered isolated cache fallback (`daphq_shared/` / `daphq_picked/`) with live progress feedback strictly for cloud-backed or sandboxed URIs (e.g., Google Drive) and never modifies or deletes user files during cache cleanup.
  * Eliminated premature `"Processing files..."` loading overlays while OS file/folder pickers are open, replacing them with an internal re-entrancy guard (`_isNativePickerOpen`).
* **Dedicated Background Isolate Data Engine (`sender_isolate_worker.dart`, `receiver_isolate_worker.dart`, `isolate_transfer_codec.dart`, `cert_fingerprint.dart`):**
  * Offloaded multi-stream v2 file reads/writes, `TinyFilePrefetcher`, `SenderFrameBufferPool`, `ReceiverPayloadBufferPool`, `ParallelReceiveSession`, `.daphq-resume` manifest persistence, and 0-byte file materialization into dedicated pure-Dart background `Isolate`s — keeping sockets and disk I/O inside the worker isolate so **zero payload bytes cross isolate boundaries** while streaming lightweight throttled progress (`100 ms`) to the UI thread.
  * Extracted pure-Dart X.509 SHA-256 fingerprint helpers (`lib/security/cert_fingerprint.dart`) so background isolates carry zero transitive `package:flutter/` or `MethodChannel` dependencies.
  * Measured loopback benchmarks: **3.2× faster 4-stream TLS 1.3 throughput** (`14.2 MB/s` → **`45.9 MB/s`**) with main-isolate frame gaps cut from `41 ms` to **`20 ms`** (locked 60 FPS), **`166.7 MB/s`** Direct bulk throughput, and **`1,222 files/s`** on tiny-file bursts.
* **Pinned Multi-Stream `tlsDataPort` with All-or-Nothing Port Election (`transfer_socket_transport.dart`, `SenderController`, `ReceiverController`):**
  * Added additive `tlsDataPortCap` negotiation inside the `v: 2` control handshake so encrypted Router LAN / High-Speed LAN transfers bind a dedicated TLS 1.3 data server inside the receiver (or reverse-bind sender) isolate, strictly pinned to `expectedPeerFingerprint`, peer IP, and TLS-exchanged `dataToken`.
  * Implemented Worker-0 all-or-nothing port election (`connectFastDataWithElection`): Worker 0 probes the dedicated port once and pins Workers `1..N-1` to the winning port, preventing split-brain sessions if a firewall blocks the ephemeral port while guaranteeing `HandshakeException` / `TlsException` certificate mismatches **never** fall back.
  * Preserves 100% seamless backward compatibility with older `v3.1.x` and `v3.2.x` peers (which simply omit `tlsDataPortCap` and continue using port `62004`).
* **Optional Creator Support & Toolchain Upgrade (`InfoDialog`, `README.md`, `docs/index.html`, `pubspec.yaml`):**
  * Added an unobtrusive **Support Project** link (`https://ko-fi.com/omarafifi`) in `InfoDialog`, `README.md`, and the official website footer.
  * Upgraded dependencies to the latest compatible releases under **Flutter 3.50.4 / Dart 3.14.4** (`flutter_markdown_plus ^2.0.2`, `material_ui ^1.14.0`, `flutter_bloc ^9.1.4`, `path_provider ^2.1.7`, `meta ^1.19.0`).

### Hardened & Fixed

* **Three-Round Adversarial Refutation Gate Hardening (`lib/protocol/`):**
  * **Stall-Proof Isolate Shutdown:** Added 5-second kill watchdogs and guaranteed `_completion` resolution in `SenderIsolateHandle.abort()`, `SenderIsolateHandle.ensureDisposed()`, and `ReceiverIsolateHandle.abort()`, eliminating permanent hangs if a worker stalls inside OS disk I/O (slow SD/USB/FUSE).
  * **Finalized-File & 100%-Flushed Integrity:** Rejected extra/duplicate `DQC2` frames targeting already-finalized files in `ParallelFileTarget.validateAndRecordChunk()` (eliminating write-budget deadlocks), kept keepalive heartbeats (`{"s":"k"}`) flowing throughout slow-disk `finalizeAndVerify()` and `emptyDirs` creation, and finalized 100%-flushed `.daphq-partial` files cleanly on transient drops during `_raf!.close()` instead of deleting completed data.
  * **Non-Destructive Fallback Handoff & Cancel Parity:** Awaited confirmed `requestMainFallbackHandoff()` (`disposeForHandoff()` / `closeWithoutDiskCleanup()`) before taking over on primary port `62004` so pre-existing resumed `.daphq-partial` + `.daphq-resume` files survive firewall fallback and transient control drops, while explicit Cancel or late `REJECTED` after worker EOF always cleans up both partials and manifests immediately.
  * **Shared-LAN Crash & Flood Resilience:** Guarded every socket accept/dispatch callback with safe `trySocketRemoteIp()` (`socket_error_mapper.dart`) and `suppressUnhandledSocketDone()` to defeat immediate-RST synchronous `getpeername` crashes, capped concurrent unauthenticated port-`62004` handshakes (`64 KB` header limit during active transfers + UI phase guard on `HEADER_TOO_LARGE`), capped pre-`READY` reverse data sockets, and signalled immediate sibling teardown on `reverseDial` errors.
* **Expanded Automated Coverage (`test/isolate_data_engine_test.dart` — 236 passing tests):**
  * Added **15 new tests** (from 221 to 236) covering lossless isolate error codec round-trips, pure-Dart isolate import-graph enforcement, MITM `tlsDataPort` pinning, LAN TLS forward & reverse isolate transfers, `v3.3 ↔ v3.1/v3.2` compatibility, hostile firewall fallback (fresh & pre-seeded resume), mid-transfer cancel & late-`REJECTED` cleanup, control drop during handoff, finalized-file duplicate-frame rejection, 100%-flushed abort finalization, port-`62004` flood/RST resilience, and reproducible TLS throughput + UI jitter benchmarks.

---

## [3.2.0] (`3.2.0+12`)

Major transfer-engine performance, resumability, High-Speed LAN intelligence, and Clean Architecture release over `v3.1.0`: adds automatic resumable transfers on unexpected drops, speed-aware routing for Gigabit Ethernet & Wi-Fi 6E/7 networks while preserving `v3.1.0` Direct 5GHz priority on standard Wi-Fi, eliminates per-chunk buffer churn with rotating buffer pools and tiny-file prefetching, reorganizes the codebase into zero-cycle layered modules with hardened 120 FPS UI, and expands automated coverage to **221 passing tests**.

### Added

* **Automatic Resumable Transfers (`TransferResumeStore`, `SenderController`, `ReceiverController`):**
  * Retains verified `.daphq-partial` progress alongside crash-safe atomic `.daphq-resume` manifests on unexpected network drops (using fast head/mid/tail 64 KB SHA-256 fingerprints and automatic 24-hour TTL cleanup), letting single-file and multi-file folder transfers pick up right where they left off on retry while keeping explicit **Cancel** immediate cleanup intact.
* **Speed-Aware High-Speed LAN / Wi-Fi 6E & 7 Routing (`SmartLinkEvaluator`, `daphq_direct_win.cpp`, `DirectFabricHandler.kt`):**
  * Reports real Windows NDIS/WLAN and Android `WifiInfo`/Ethernet link speed, band, and Wi-Fi generation via additive `LanLinkMetrics` telemetry.
  * Keeps transfers on encrypted **High-Speed LAN** only when OS telemetry on both peers positively confirms a faster link (`>= 1GbE Ethernet ↔ Ethernet`, `>= 1GbE Ethernet ↔ Wi-Fi 6+ >= 1200 Mbps`, or `Wi-Fi 6E/7 >= 2400 Mbps` on both sides) — strictly preserving `v3.1.0` Direct 5GHz priority on standard Wi-Fi routers and unknown/older peers.
  * Surfaces **`High-Speed LAN • Encrypted`** / **`High-Speed LAN`** route badges in `DeviceTransferMenu` and `TransferProgressView`.

### Changed & Improved

* **High-Throughput Transfer Engine & Tiny-File Pipeline (`lib/protocol/`):**
  * Replaced per-chunk heap allocations with flush-safe rotating buffer pools (`SenderFrameBufferPool`, `ReceiverPayloadBufferPool`), tuned Windows data-worker `SO_SNDBUF` to `4 MB` while preserving `TCP_NODELAY` and Android/Linux kernel auto-tuning, and added file-density-aware receiver watermarks (`16–32 MB`) plus adaptive stream scaling (fast single-stream path for small transfers `< 2 MB` to skip extra handshakes).
  * Added bounded tiny-file read prefetching (`TinyFilePrefetcher`) sharing small slabs with sender workers to hide disk `open()` latency across multi-thousand-file folders.
* **Clean Layered Architecture & Crash-Safe Local Storage (`lib/`):**
  * Reorganized `lib/` into zero-cycle layered packages (`core/`, `models/`, `security/`, `fabric/`, `protocol/`, `platform/`, `services/`, `cubits/`, `views/`), decomposing `SenderController`, `ReceiverController`, `DiscoveryService`, and `TransferCubit` into focused, descriptive units (`single_stream_*`, `parallel_*`, `frame_codec`, `transfer_protocol`, etc.).
  * Unified local store writes behind `AtomicFileWriter` with `.bak` crash recovery and a root-zone `AsyncSerialQueue` across `HistoryService`, `TrustedDevicesService`, `DeviceIdentityService`, `ReceiveFolderStore`, and `TransferResumeStore`.
  * Decoupled `UpdateService` from UI via `UpdateDownloadController`, added back-button protection (`PopScope`) during active downloads, extracted shared glass/dialog/pill UI primitives, and hardened `OrbitalRadar` and progress animations for locked 120 FPS rendering.
* **Expanded Automated Coverage (`test/` — 221 passing tests):**
  * Added **23 new tests** (from 198 to 221) covering buffer pool reuse & flush isolation, tiny-file prefetching, end-to-end single-file & folder resume, SmartLink High-Speed LAN vs Direct 5GHz fail-safe routing, reproducible loopback throughput/memory benchmarks, `OrbitalRadar` 4-quadrant tap hit-testing, and `.bak` crash recovery.

### Fixed

* Fixed the dead 200ms server-rebind cooldown guard in `ReceiverController.startReceiver()`, duplicate stream subscription and ignored icon parameter in `DiscoveryStatusBanner`, premature text truncation in `UnifiedAddButton`, `OverlayEntry` disposal in `CustomSnackBar`, double-tap `http.Client` leaks and unhandled `IOSink.done` errors in `UpdateDownloadController`, and race guards in `AndroidShareIntakeService` and deferred picker callbacks.

---

## [3.1.0] (`3.1.0+11`)

Major security, reliability, and UX polish release over `v3.0.0`: eliminates transfer race conditions and large-folder cancel freezes, prioritizes deterministic Windows 5GHz Mobile Hotspot hosting with automatic fallbacks, enforces strict TLS 1.3 security on shared Wi-Fi networks, preserves exact shared filenames and empty folder trees, upgrades Trusted Devices management & everyday-user onboarding, hardens Android 16 & Windows native Direct Wi-Fi lifecycles, adds 1-tap retry and live route visibility, and expands automated coverage to **198 passing tests**.

### Added

* **Full Folder & 0-Byte Fidelity (`SenderController`, `ReceiverController`):**
  * Preserves nested empty subfolders (`emptyDirs`) alongside regular files, supports standalone empty folders and 0-byte files end-to-end, and prevents file-vs-empty-folder naming collisions during batch staging.
* **1-Tap Transfer Retry & Live Route Awareness (`TransferCubit`, `TransferProgressView`, `DeviceTransferMenu`):**
  * Added a 1-tap **Retry** action directly on failed outgoing transfer cards while retaining the target peer and file batch safely even after staging is cleared.
  * Added live route badges (`Direct 5GHz Wi-Fi`, `Direct Hotspot`, `Wi-Fi Network • Encrypted`, `Device offline`) and selection guidance directly inside `DeviceTransferMenu` and `OrbitalRadar`, plus empty-radar onboarding guidance.
* **Fast Direct Fallback Signaling (`v2_protocol_framing.dart`, `DirectNativeBridge`, `DirectFabricHandler.kt`, `direct_fabric_plugin.cpp`):**
  * Added correlated `joinFailed` and `hostFailed` signaling with `requestId`/`targetRequestId` so pre-bytes Direct setup failures switch to the alternate host or Router LAN immediately instead of waiting for connection timeouts.
* **Android Share Processing Indicator (`NativeShareHandler.kt`, `NativeShareService`):**
  * Emits cooperative `start`/`done`/`cancelled` share stream events with live `"Processing files..."` feedback while staging large shared items from the Android Share sheet.
* **Smart Trusted Devices Management (`TrustedDevicesDialog`, `AuthDialog`, `TrustedDevicesService`):**
  * Highlights currently reachable trusted peers with an **`Active now`** badge, tags stale duplicate keys left behind by reinstalls or data clears as **`Older key`**, shows **`Last used`** timestamps alongside key prefixes, sorts active peers first, and adds 1-tap **`Remove older`** cleanup (`revokeTrustedDevices`).
  * Detects when an incoming transfer arrives with a new verified identity matching an existing trusted device name/platform and surfaces an opt-in **`Replace older "<name>" key`** option inside `AuthDialog`.

### Security

* **Strict Shared-LAN TLS 1.3 Enforcement & Direct `dataToken` Authentication (`ReceiverController`, `SenderController`, `TransferCubit`):**
  * Never downgrades shared Router LAN TLS 1.3 transfers to an unencrypted `dataPort` — `startReceiver` scopes private Direct link authorization per peer IP subnet (`isPrivateDirectLinkForPeer` + `activeTransferIsPrivateDirect`) so concurrent or winding-down Direct sessions never expose plaintext `fastDataServer`, stall `READY` on Direct frequency resolution, or attach Direct route badges to Router LAN transfers, and link-type authorization is decoupled completely from remote `freqMhz` metadata.
  * On private WPA2-PSK Direct P2P / Hotspot links, ephemeral fast data workers now enforce **both** peer IP pinning and a per-session `dataToken` exchanged inside the TLS control handshake, with automatic fallback to the TLS primary port if blocked.
* **Hardened Direct Control & Windows Ephemeral WLAN Profiles (`TransferCubit`, `daphq_direct_win.cpp`):**
  * Enforced session-owner authorization on Direct `teardown` (`unauthorizedTeardown`), atomic lock claims on LAN/BLE `startHostAndWait`/`joinHost`, and strict beacon-prefix + reverse-connect + `reverseToken` validation for untrusted BLE `joinHost` requests on Windows (preventing Evil-Twin hijacks while supporting Android 16 `AndroidShare_XXXX` 5GHz LOHS).
  * Switched Windows Direct client Wi-Fi connections to ephemeral temporary profiles with unconditional teardown deletion (`WlanDeleteProfile`), leaving zero persisted Direct Wi-Fi profiles on Windows.

### Changed & Improved

* **Original Shared Filenames Preserved Verbatim (`NativeShareHandler.kt`):**
  * Isolated shared URIs into deterministic hash subdirectories (`daphq_shared/<hash>/<originalName>`) instead of prepending hash prefixes to filenames, keeping received filenames clean and identical to the source.
* **120 FPS UI & Responsive Layout Polish (`lib/views/`):**
  * Cached radar sweep painters and isolated dashboard rebuilds, suppressed redundant `PeerRegistry` stream emissions on BLE RSSI-only heartbeats, moved radar pulse control into `BlocListener`, and replaced nested `AnimatedContainer` churn inside `AnimatedBuilder`.
  * Refactored `DeviceTransferMenu` onto a single persistent `CustomScrollView` (fixing mid-drag `DraggableScrollableSheet` interruptions), pinned `InfoDialog` actions, added full dark-theme `MarkdownStyleSheet` styling and active **Cancel** support to `UpdateDialog`, and verified overflow-free layouts down to `320×540` and `720×420` at `1.5×` text scaling.
* **Transfer History Fast-Scroll Optimization (`HistoryDialog`, `HistoryService`):**
  * Gave `HistoryDialog`'s `ListView.builder` a uniform `prototypeItem` extent (eliminating scroll-extent estimation drift during rapid desktop scrollbar drags while keeping the clean default Windows scrollbar look), precomputed relative dates (`formattedDateAt`) & file icons once per load, extracted stateless `_HistoryTile` cards, applied desktop `ClampingScrollPhysics`, isolated desktop dialog repaints in `RepaintBoundary`, and wrapped status pill labels in `Flexible` to prevent tight `1.5×` mobile overflows.
* **Zero-Flash Windows Startup (`DesktopWindowHelper`, `main.dart`):**
  * Deferred `window.show()` and focus until after the first painted frame on Windows, eliminating the unpainted startup window flash.
* **Everyday-Friendly Onboarding, README & Website (`InfoDialog`, `AppConstants`, `README.md`, `docs/`):**
  * Replaced outdated manual Wi-Fi/Hotspot prompts and the bottom `Pro Tip` card in `InfoDialog` with 3 plain-language steps covering automatic radar discovery, whole-folder & Share/drag sending, and optional `"Trust this device"` auto-accept.
  * Refined user-facing copy across `README.md` and the website (`docs/index.html`, `docs/js/main.js`) to remove technical jargon and match launch-ready automatic discovery/receiving.
* **Website & Toolchain Upgrades:**
  * Updated official website links across the app, documentation, and metadata to **`https://daphq.omar-afifi.com/`**.
  * Upgraded dependencies and platform tooling to **Flutter 3.50 / Dart `^3.14.0`**, **Gradle 9.5.0 / AGP 9.3.1 / Kotlin 2.4.20**, `material_ui ^1.13.0`, `window_manager ^0.7.2`, `file_picker ^13.6.3`, `permission_handler ^13.1.1`, `flutter_foreground_task ^11.0.3`, `package_info_plus ^10.2.2`, `device_info_plus ^13.3.0`, and `flutter_markdown_plus ^1.1.0`.
* **Deterministic Windows 5GHz Direct Priority & Codebase Cleanup (`SmartLinkEvaluator`, `TransferCubit`, `DirectFabricHandler.kt`, `lib/`):**
  * Restored **Windows 5GHz Mobile Hotspot** as the primary Direct host for Android ↔ Windows transfers when Windows supports 5GHz SoftAP (delivering stable 5GHz 80MHz speeds and eliminating foreign-SSID Bitdefender warnings on Windows while keeping outbound-from-Windows TCP and one-time deterministic-PSK reconnects), with automatic zero-flash failover to Android 5GHz hosting (including reverse-connect `direct5gUnsupported` fallback without redundant BLE stalls), explicit `senderCanHost5g` signaling over LAN/BLE, and Android 16 `SoftApConfiguration` bitmask band checks.
  * Removed legacy `"Ready & Waiting"` strings and unused constants/helpers across controllers, services, fabric, and UI widgets; consolidated shared formatting, file-opening, ECDSA proof, socket-connect, and responsive layout helpers.

### Fixed

* **Transfer State, Cancel ANR & Concurrency Races (`SenderController`, `ReceiverController`, `TransferCubit`, `TransferProgressView`):**
  * Eliminated pre-send and post-completion error flashes, hid `0.0 MB/s` outside active byte-transfer phases, kept hosted Direct Wi-Fi sessions alive in the background until the sender reads the final `{"s":"d"}` ACK (`waitForPendingFinalAck` + `BufferedSocketReader.closedFuture`), isolated rapid Cancel + Retry sessions in `SenderController` (`activeTransferSeq` + `sendToken`) so cancelling during Direct setup never resurrects failover transfers or corrupts 5GHz capability state, rejected incoming transfers with `BUSY` while sending (`isBusyProvider`), and preserved cancelled-receive history entries when `cancelReceiving()` clears active state synchronously (including late cancels during final-ACK).
  * Fixed mid-transfer v2 cancellation racing into a fake `"Finishing up..."` (`100%`) state by making `_V2ReceiveSession.abort()` idempotent and synchronous-first, guarded v1/v2 write drains against post-abort renames and unclosed file handles (`closeFutures`), eliminated Android UI-thread ANR freezes on multi-thousand-file folders by cleaning only touched `.daphq-partial` targets asynchronously, eliminated per-file `fsync()` (`RandomAccessFile.flush()`) stalls + added a direct single-write fast path for tiny complete files (`<= 64 KB`, skipping `.daphq-partial` + `rename` overhead on Android FUSE while keeping atomic `.daphq-partial -> rename` for all files `> 64 KB`) + deduplicated parent directory creation + bounded concurrent v2 disk pumps (`maxActiveFilePumps = 16`) + tightened per-worker `BufferedSocketReader` watermarks (`4 MB` high / `2 MB` low = `16 MB` total instead of `128 MB`, keeping sender/receiver progress tightly synced) + progress-gated v2 control keepalive (`{"s":"k"}`) resetting flush/finalize timers while the receiver is actively writing + frame-count flush batching (`socketFlushMaxFrames = 64`) + generous mid-transfer timeouts (`60s` flush / `45s` payload chunk) so giant tiny-file code trees (`node_modules`) transfer cleanly on Android FUSE without false `"Connection lost during transfer"` timeouts, and added bounded flush timeouts + instant abort listeners + narrowed control-channel `REJECTED` grace window (preserving real hard Wi-Fi drop errors) + `suppressUnhandledSocketDone` in `SenderController` so Windows never hangs on a stalled/crashed peer or leaks unhandled `Socket.done` errors.
  * Unified `SmartLinkEvaluator.resolveUseReverseConnect` across initial planning and bidirectional same-OS host fallbacks (`Android ↔ Android`, `Windows ↔ Windows`), replaced permanent 5GHz peer fallback exclusions with TTL-based retry windows, re-armed hosted Direct watchdogs across long transfers and open `AuthDialog` prompts (with immediate teardown on decline), bound reverse-accept wait loops to session epochs, wired delayed Direct frequency propagation (`resolveDirectFrequency`), replaced dead-end fallback UI actions with dismissable recovery buttons, and stopped `_waitForHostedClientIp` from selecting unrelated pre-existing hotspot clients before the real peer joins.
* **Windows & Android Native Stability (`daphq_direct_win.cpp`, `direct_fabric_plugin.cpp`, `DirectFabricHandler.kt`, `NativeShareHandler.kt`, `NativeFolderHandler.kt`, `picked_directory_resolver.dart`):**
  * Serialized Windows `start_host` / `stop_session` operations (`session_op_mu`) without blocking WinRT teardown inside `handle_mu`, stopped mismatched stale `DIRECT-DQ-*` hotspots before reconfiguring band/PSK, parsed `senderCanHost5g` in Windows BLE GATT requests for Android parity, refined Android 16+ `SoftApConfiguration.channels` dual-band checks, unregistered lost `NetworkCallback`s on `onNetLost()`, and honored `allow24GhzFallback` on Windows Direct hosting.
  * Fixed Android Activity leaks, moved share cache cleanup off the UI thread, prevented share-intent re-processing (`EXTRA_SHARE_CONSUMED`), replaced manual SAF URI concatenation with `DocumentsContract.buildDocumentUri`, and fixed `resolvePickedDirectoryPath` double-decoding (`%` / `%20`), NTFS/ext4/F2FS volume UUIDs, and `raw:` path traversal checks.
* **Updater & Menu Edge Cases (`UpdateDialog`, `DeviceTransferMenu`, `CustomSnackBar`, `TrustedDevicesDialog`):**
  * Guarded `UpdateDialog` downloads with a monotonic sequence token (`_downloadSeq`) and per-attempt `.partial.$seq` files so cancelling during SHA-256 verification or rapid Cancel → Retry never installs a cancelled package or deletes an active retry.
  * Fixed 1-peer offline detection (`[peer] -> []`) and auto-dismiss on incoming receive in `DeviceTransferMenu`, stabilized `CustomSnackBar` timer refresh, and moved `TrustedDevicesDialog` `SafeArea` inside the sheet background.
* **First-Run Empty Trust Store & Windows MSVC C4190 (`TrustedDevicesService`, `TransferCubit`, `daphq_direct_win.cpp`):**
  * Fixed `Unsupported operation: Cannot modify an unmodifiable list` in `TrustedDevicesService.listTrustedDevices()` before any trusted device store exists on disk, and refreshed `lastSeen` / `displayName` after verified successful outgoing transfers too.
  * Moved `DeriveStableDirectPsk` out of the `extern "C"` linkage block into the anonymous C++ namespace in `windows/direct/daphq_direct_win.cpp`, resolving MSVC `warning C4190`.
* **Automated Regression Coverage (`test/` — 198 passing tests):**
  * Expanded the suite from **118 to 198 automated tests** covering TLS pinning, subnet-scoped Router LAN strict TLS isolation, Direct `dataToken` rejection, Windows 5GHz priority & bidirectional `direct5gUnsupported` / 2.4GHz offline BLE failovers, Refutation Gate post-cancel failover & teardown isolation, BLE `senderCanHost5g` parity, AuthDialog watchdog/decline teardown (including visible prior completion screen), epoch-scoped reverse-accept abort signals, delayed 5GHz frequency propagation, background final-ACK Direct teardown & `stop()` inline abort safety, 1000-file v2 double-cancel safety, stalled-flush timeouts, real multi-stream 4-worker E2E folder/cancel/reverse-connect stress suites, Trusted Devices live/stale key cleanup & same-name key replacement, empty trust-store safety, `HistoryDialog` 300-entry rapid scroll stability, `InfoDialog` onboarding copy, `SenderController` cancel+retry isolation, same-OS bidirectional Direct flips, Windows BLE/teardown guards, SAF resolution, and responsive UI/click-path regressions.

---

## [3.0.0] (`3.0.0+10`)

Major architectural upgrade over `v2.3.1`: introduces the **Zero-Touch 5GHz Direct Wi-Fi & BLE Fabric**, multi-stream **80–90+ MB/s** raw TCP transfers, hardware-backed device identity & trust, typed state lifecycle, HiDPI visuals, redesigned user-focused documentation/website, and 118 automated tests.

### Quick Comparison: v2.3.1 vs. v3.0.0

| Area | v2.3.1 | v3.0.0 |
| :--- | :--- | :--- |
| **Discovery & Linking** | UDP LAN broadcast (`62005`) + manual hotspot/IP entry | **BLE GATT + UDP discovery** (`62005` + fallbacks `42605–42607`) with zero-touch **5GHz Direct Wi-Fi** pairing |
| **5GHz Reliability** | Manual hotspot setup; repeated Android Wi-Fi pickers or 2.4GHz drops | Deterministic `(SSID, PSK)` pairing, **bidirectional 5GHz host flip**, and manual Windows Hotspot preservation |
| **Transfer Engine** | Single-stream v1 TCP (`1 MB` socket flush threshold) | **Multi-stream v2 raw TCP framing**, reverse-connect topology, zero-copy chunk slicing, and **8 MB** flush threshold |
| **Security & Trust** | Basic receiver accept prompt | **EC P-256 identity**, **SHA-256 TLS pinning** on control links, **4-digit SAS codes**, **Trusted Devices**, and path-traversal sanitization |
| **State & Desktop IPC** | String-based status matching & polled `.tmp`/`.json` queue | Typed **`TransferPhase`** state machine, session cancellation tokens, OS `Directory.watch` IPC, and **118 tests** |
| **Branding & Toolchain** | Startup icons, Gradle/AGP v8, legacy website/README | **8-frame HiDPI `.ico`**, **Gradle 9.3.1 / AGP 9.1.0 / Kotlin 2.4.0**, plain-language errors, and redesigned **README** & **Website** |

### Added

* **Zero-Touch 5GHz Direct Wi-Fi & BLE Fabric (`lib/fabric/`, `windows/direct/`, `DirectFabricHandler.kt`):**
  * **Android Native Radio Bridge (`DirectFabricHandler.kt`):** Added out-of-band BLE GATT advertising/scanning & control characteristics, deterministic 5GHz Wi-Fi Direct Group Owner negotiation, automatic `WifiNetworkSpecifier` linking, client frequency measurement when SoftAP reports `0`, and direct shortcut routing (`nextStepAfterChannels`) when `allow24GhzFallback` is disabled.
  * **Windows Native Radio Bridge (`windows/direct/daphq_direct_win.cpp`, `direct_fabric_plugin.cpp`):** Added native WinRT `NetworkOperatorTetheringManager` SoftAP hosting, Wi-Fi Direct support, WLAN performance mode toggling (`SetWlanInterfacePerfMode`), and active-transfer power locks.
  * **Smart Link Evaluator (`SmartLinkEvaluator`, `PeerRegistry`, `BleBeaconCodec`):** Encodes compact 22-byte BLE manufacturer payloads, deduplicates peers across LAN + BLE into `UnifiedPeer` models, and plans Direct 5GHz, manual hotspot reuse, reverse-connect, or transparent LAN fallback routes.
  * **Bidirectional 5GHz Host Flip:** When a device rejects or fails 5GHz Direct group creation (`direct5gUnsupported`), Daphq caches the peer capability (`_peersLackingDirect5gHost`), updates local capability broadcasts (`_applyLocalCapabilities`), and flips 5GHz SoftAP hosting to the capable side automatically.
* **v2 Multi-Stream Transfer Protocol (`v2_protocol_framing.dart`, `SenderController`, `ReceiverController`):**
  * Concurrent worker sockets (`SocketOption.tcpNoDelay`) using raw TCP for bulk payloads while reserving pinned TLS for control handshakes (`startHostAndWait`, `joinHost`) and reverse-connect coordination.
  * Non-ephemeral fallback ports outside Windows Hyper-V/WSL NAT ranges (`transferFallbackPorts: [42604, 42608]`, `discoveryPorts: [62005, 42605, 42606, 42607]`) propagated cleanly into BLE beacons and host responses.
  * Raised `socketFlushThresholdBytes` from `1 MB` to **`8 MB`** (`8 * 1024 * 1024`) and emitted `reportBytesSent` immediately upon socket writes so Windows and Android speeds (**80–90+ MB/s** on 5GHz) and progress bars stay synchronized.
* **Device Identity, Control TLS & Trusted Devices (`lib/security/`, `TrustedDevicesDialog`):**
  * **EC P-256 Identity (`DeviceIdentityService`):** Generates and persists per-device EC P-256 keys/certificates and computes SHA-256 DER fingerprints.
  * **Short Authentication Strings (`computeSasCode`):** Derives a symmetric, order-independent 4-digit SAS verification code (`daphq-sas-v2`) shown during authorization.
  * **Trusted Devices Store (`TrustedDevicesService`, `TrustedDevicesDialog`):** Serialized trust store allowing users to inspect/revoke trusted peers and immediately aborting transfers (without falling back) on MITM `fingerprintMismatch`.
* **HiDPI Brand Refresh:**
  * Updated circular DQ logo (`assets/logo.png`), crisp Android adaptive monochrome icons across all densities (`mdpi` through `xxxhdpi`), and an **8-frame HiDPI `app_icon.ico`** with dynamic Windows DPI loading (`win32_window.cpp`, `flutter_window.cpp`).
* **Automated Test Suite (`test/` — 8 suites, 118 passing tests):**
  * Added full coverage across `receiver_security_test.dart`, `security_and_fabric_test.dart`, `transfer_protocol_test.dart`, `transfer_cubit_fabric_test.dart`, `transfer_cubit_and_ui_test.dart`, `desktop_integration_service_test.dart`, `history_service_test.dart`, and `update_service_test.dart`.

### Changed & Improved

* **Zero-Prompt Reconnects on Consecutive 5GHz Transfers:**
  * Derived deterministic 12-character WPA2 passphrases (`DeriveStableDirectPsk`) tied to the host's stable tag so Android keeps honoring its one-time first-use `WifiNetworkSpecifier` approval across subsequent sessions instead of re-prompting.
  * Added `TetheringOperationalState::InTransition` wait loops and transient `StartTetheringAsync` retry in `daphq_direct_win.cpp`, skipped redundant `ConfigureAccessPointAsync` writes when SSID/PSK/band already match, and skipped restoring temporary `DIRECT-DQ-` configs during session teardown.
  * Added `_sendLanDirectControlWithRetry` (up to 3 attempts at `500ms` on transient `SocketException`/`TimeoutException`) for `joinHost` and `startHostAndWait` while Android finishes re-associating with the router Wi-Fi after an earlier Direct transfer.
* **Manual Windows Mobile Hotspot Preservation:**
  * Detects when Windows Mobile Hotspot is already active manually (non-`DIRECT-DQ-` SSID), leaves its custom name and password intact, routes transfers through it directly, and leaves it running after completion.
* **Typed Transfer State Machine (`TransferPhase`):**
  * Replaced string-matched status comparisons with strongly typed `TransferPhase` lifecycles and `_sendSessionToken` isolation guards, keeping completed transfer cards intact when background receiver restarts reset to idle, and enabling instant cancellation across active workers and foreground teardown (`waitForPendingRejection`).
* **Cleaner UI, Friendly Diagnostics & Performance:**
  * Removed distracting protocol clutter badges (`LAN`, `BLE`, `5G+LAN`) from the Orbital Radar (`orbital_radar.dart`), translated cryptic socket errors into everyday user-friendly guidance, and throttled Android foreground progress notifications (`1500ms`).
  * Isolated high-frequency animations inside `RepaintBoundary`, gated idle tickers, eliminated `double.infinity` bounds across layouts, and fixed desktop pointer/scroll deadlocks after native file picker modals.
  * Switched desktop Share/Explorer queue IPC (`DesktopIntegrationService`) from polling to event-driven OS `Directory.watch`.
  * Upgraded toolchain & packages to **Gradle 9.3.1**, **AGP 9.1.0**, **Kotlin 2.4.0**, **Dart `^3.11.4`**, `file_picker ^13.3.3`, `flutter_markdown_plus ^1.0.12`, and `basic_utils ^5.8.2`.
  * Cleaned up `build_and_export.ps1` (removed unused `.sha256` sidecar output and commented AAB stubs), removed unused Dart files (`core.dart`, `section_title.dart`, `status_text.dart`), and completely redesigned `README.md`, `CHANGELOG.md`, and the `docs/` website for everyday users (including the restored & upgraded interactive constellation canvas `network-bg.js` with `prefers-reduced-motion` and pause toggle support).

### Fixed

* **Receiver Security & Atomic Disk Finalization (`ReceiverController`):** Blocked `..` traversal, absolute POSIX/Windows drive paths, empty paths, and Windows-reserved filenames (`safeRelativePath`); wrote incoming transfers to `.daphq-partial` temporary files before atomic final rename; deduplicated colliding relative paths within a single batch (`SenderController`); and preserved existing files via automatic safe renaming (`photo (1).jpg`).
* **Service & Updater Reliability:** Serialized `HistoryService` and `TrustedDevicesService` writes to prevent concurrent write loss; freed Win32 mutex name buffers properly (`DesktopIntegrationService`); isolated updater downloads (`UpdateService`) and awaited size + `.sha256` digest verification when sibling digest assets are published; surfaced share-intent copy failures cleanly (`NativeShareService`).
* **Android Release Build R8 Crash:** Added `com.omarafifi.daphq.**` keep rules in `android/app/proguard-rules.pro` fixing `ArrayIndexOutOfBoundsException` in `:app:minifyReleaseWithR8`.

---

## [2.3.1] (`2.3.1+9`)

### Fixed
* Removed startup `regsvr32 DaphqShellExt.dll` context-menu registration from `lib/main.dart`, eliminating unnecessary Windows system prompts and Explorer DLL lock conflicts during updates and app restarts.

---

## [2.3.0] (`2.3.0+8`)

### Added
* **Native Android Share & Folder Handlers (`NativeShareHandler.kt`, `NativeFolderHandler.kt`, `NativeShareService`):** Replaced the third-party `share_handler` plugin with dedicated native Kotlin handlers (`MethodChannel`) for system Share intents and modern Android SAF/FileProvider directory opening.
* **Persistent Receive Directory:** Saved the user's custom receive folder path across app restarts instead of resetting to the default Downloads folder.
* **Background-to-Foreground Auth Bring-Up:** Added Windows/mobile bring-to-foreground support when an incoming authorization request arrives while minimized or behind other windows.
* **Batch Scanning Overlay & `locatingFolder` State:** Added chunked file discovery checks and a loading state/overlay when inspecting large folders so the interface never freezes.
* **Interactive Showcase Assets:** Recorded and added `Demo.gif` across `README.md` and the `docs/` website.

### Changed & Fixed
* **Non-Blocking Receiver Accept Loop (`ReceiverController`):** Moved per-connection handling into an asynchronous closure inside the listening `ServerSocket` loop so handling one peer never blocks accepting or rejecting subsequent requests.
* **Safe Startup Cache Cleanup:** Cleared stale temporary app cache on startup only when the app was **not** launched via an incoming Share intent, preventing shared staged files from being deleted mid-launch.
* Temporarily added `regsvr32` Shell Extension registration on Windows startup (removed cleanly in `v2.3.1`).

---

## [2.2.0] (`2.2.0+5`)

### Added
* **Direct 5GHz Speed Tip (`DirectTransferTipDialog`):** Added an educational dialog and speed recommendation prompt guiding users toward 5GHz Wi-Fi / Hotspot connections.
* **Website OS-Aware Primary CTAs:** Updated `docs/js/main.js` so Windows visitors see **Download for Windows** and Android visitors see **Download for Android** promoted cleanly.

### Changed & Improved
* **Zero-Delay Accept Handshake (`ReceiverController`):** Started pre-fetching free storage space asynchronously (`1500ms` timeout) *in the background* while the authorization dialog is on screen instead of blocking after the user taps Accept, immediately transitioning UI status to `"Connecting & Starting..."`.
* **Responsive Batch Enumeration (`SenderController`, `UnifiedAddButton`):** Switched folder checks to async loading states and emitted `analyzeCount` progress updates every **50 files** instead of waiting >2 seconds before showing feedback.
* **Socket Buffering & Radar Polish (`AppConstants`, `OrbitalRadar`, `TransferProgressView`):** Tuned socket/UI updates and refined the orbital radar and transfer progress views.

---

## [2.1.0] (`2.1.0+3`)

### Added
* **Unified Dashboard & Orbital Radar (`UnifiedDashboard`, `OrbitalRadar`, `AnimatedBackground`):** Replaced separate Sender/Receiver/Devices panels with a single unified command dashboard centered around an animated Orbital Radar and constellation backdrop (`desktopScale` responsive scaling).
* **Persistent Transfer History (`HistoryService`, `HistoryDialog`):** Logged past sends and receives locally with status outcomes, expanded history retention limit, and tap-to-open access for received files.
* **In-App GitHub Updater (`UpdateService`, `UpdateDialog`):** Enhanced release checking and download/install dialogs, automatically skipping updates that lack an asset matching the current OS.
* **Rich File Icons (`FileUtils`):** Added typed file icons across staging menus and transfer items.
* **Active Receive Cancellation:** Enabled cancelling in-progress incoming file transfers cleanly from the receiver side (`_isActiveTransferCancelled`).

### Changed & Fixed
* **Small-File Memory Buffer Optimization (`ReceiverController`):** Buffered files **`<= 512 KB`** in memory (`BytesBuilder(copy: false)`) before flushing while streaming larger files via `IOSink`, plus cached `createdDirs` directory checks and batched `closeFutures` to reduce small-file disk syscalls dramatically.
* **Native Windows Lifecycle (`windows/`):** Added local single-instance mutex and clean `ExitProcess` handling, cached `isDirectory` results during staging, removed staggered list-entrance animations, reduced heavy card shadows, and broadened socket failure checks.

---

## [2.0.0] (`2.0.0+2`)

### Added
* **Automatic Network Discovery Engine (`DiscoveryService`, `DiscoveryModel`, `DiscoveryStatusBanner`):** Added UDP local network discovery on port `62005` (`3s` broadcast interval), `OFFLINE` bye signals, IP caching, connectivity-aware auto-recovery watchdog, `noConnection` status tracking, and Windows ICS/Hotspot port-conflict troubleshooting guidance.
* **Whole-Folder Sync & Smart Batch Menus (`UnifiedAddButton`, `DeviceTransferMenu`):** Added recursive async directory traversal preserving exact subfolder trees, batch multi-file staging with selection banners, and platform-specific Smart Add menus (Files, Folders, Photos, Videos).
* **System-Wide File Sharing:** Integrated mobile sharing via `share_handler`, Windows single-instance launch deduplication (`DesktopIntegrationService`), drag/drop/file-argument launch queuing, and `"Open Received Folder"` (`Process.run` on desktop, SAF/FileProvider on Android).
* **Real-Time Analytics & Guardrails:** Added total batch byte tracking, live ETA estimates, `1.0` completion progress clamping, peer device names on prompts/status updates, pre-transfer disk-space validation (`storage_space`), filename sanitization, and `15s` active socket transfer timeout (`AppConstants.transferTimeoutSeconds`).
* **Project Website Launch (`docs/`):** Published the official GitHub Pages site with dynamic GitHub Releases integration, `network-bg.js` interactive background, interface showcase screenshots, and speed comparison section.

### Changed & Fixed
* Decoupled sending and receiving states cleanly inside `TransferCubit` and reorganized widgets into `common/`, `sender/`, and `receiver/` modules (`InfoDialog` replaced static instructions cards; `1 MB` `socketFlushThresholdBytes` and `1 MB` JSON header size cap).
* Locked mobile orientation to portrait, tailored Android storage/notification permissions by SDK version, prevented crashes on malformed UDP discovery packets, and ensured all file sinks and sockets close reliably inside `finally` blocks.

---

## [1.0.0] (`1.0.0+1`)

Initial public release establishing Daphq's cross-platform Windows & Android architecture and bare-metal TCP streaming engine *(including initial prototype, pre-1.0 `beta-1.1`/`v1.1`/`1.1-v` milestones, and final `v1.0.0` release)*.

### Added
* **Raw TCP Streaming Core (`SenderController`, `ReceiverController`):** Split the initial `TransferController` prototype into dedicated `SenderController` and `ReceiverController` classes communicating over port `62004` with `SocketOption.tcpNoDelay` (disabling Nagle's algorithm) and `2 MB` buffered socket flushing, bypassing HTTP overhead.
* **Zero-Copy Receiver Slicing & Collision Safety:** Used `Uint8List.sublistView` boundary slicing for incoming binary streams, capped JSON metadata headers at `1 MB`, and implemented metadata handshakes with automatic duplicate file renaming.
* **Authorization, Cancellation & Error Diagnostics (`TransferCubit`, `TransferState`, `AuthDialog`):** Implemented BLoC/Cubit state management, interactive receiver accept/reject prompts before writing bytes, bidirectional transfer cancellation with remote disconnect detection, and human-readable socket error mapping.
* **Background Persistence & Desktop Support:** Added Android Foreground Service (`flutter_foreground_task`) with notification Stay-Alive controls and battery optimization/storage permission flows, plus responsive Windows desktop sizing via `window_manager` and title-bar icon integration (`Runner.rc`, `app_icon.ico`).
* **Initial In-App Update Checker & UI Kit:** Added GitHub Releases update checking (`UpdateService`, `UpdateDialog`), custom dark theme (`AppColors`), `DaphqCard`, `AnimatedPressButton`, `TransferProgressView`, global overlay `CustomSnackBar`, Android adaptive launcher icons, ProGuard & `key.properties` release signing setup, MIT `LICENSE`, and pruned unused template targets (`ios`, `linux`, `macos`, `web`) to focus natively on Android and Windows.
