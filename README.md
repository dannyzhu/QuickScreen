# QuickScreen

**QuickScreen** is an open-source, pure-LAN cross-platform screen casting and zero-driver wireless extended display suite for **Android TV / TV Boxes**, **macOS 14.2+**, **iOS / iPadOS (native AirPlay)**, and **Windows (Phase 2)**.

- **Pure-LAN Autonomous Architecture**: Zero mandatory cloud servers. Designed equally for enterprise meeting rooms, hotel/showroom signage, and home living-room wireless displays.
- **Dual-Engine Android TV Receiver**: Runs vendored native AirPlay (`UxPlay` C core + `libplist` + `OpenSSL` JNI: screen mirroring, `Media3 ExoPlayer` HLS/MP4 video casting, RAOP audio, `_airplay._tcp`/`_raop._tcp` mDNS) alongside `QuickScreen Direct` (Rust TLS 1.3 + UDP/TCP protocol core) under a single `CastSessionCoordinator` hardware-decoder arbiter.
- **Zero-Driver macOS 14.2+ Wireless Extended Display**: Native Swift 6 app using `CGVirtualDisplay` (`1080p60` default, `4K60`, and `4K HiDPI Retina`), `ScreenCaptureKit` + zero-B-frame `VideoToolbox` hardware encoding with separated `CSD`/IDR frames, macOS 14.2+ `CATapDescription` process audio tap with shared A/V session clock and automatic local-speaker muting, and **15-second monotonic Wi-Fi drop virtual display keep-alive**.
- **QR-Code Mobile Web Admin**: Embedded Ktor CIO HTTP + WebSocket server on the TV serving a responsive H5 SPA (same-origin guard, WS `AUTH` handshake + immediate session revocation on password change, multi-tab live sync, `>= 44×44px` touch targets, 30Hz preview sliders, Canvas image compression, safe `.qsbackup.zip` cloning, and binary-AXML-validated LAN APK updates).
- **Cross-VLAN Connectivity**: mDNS discovery (`_quickscreen._tcp.local.`) paired with a reversible 6-character Crockford Base32 **Quick-Connect Code** (e.g. `192.168.1.88:9870` ↔ `000-5CC`), direct `IP[:Port]` fallback, TLS 1.3 TOFU control channel (`9870`), and HMAC-authenticated UDP (`9871`) → TCP (`9870`) channel-1 media fallback.

---

## Verification & Delivery Status

Per [docs/05-v1-pre-device-review.md](docs/05-v1-pre-device-review.md) §2.1, QuickScreen distinguishes **automated + live emulator verification** from **pending physical hardware acceptance**:

| Verification Scope | Status | Evidence |
| :--- | :--- | :--- |
| **本机自动化与模拟器端到端已验证** (Automated & Live Emulator E2E) | **PASSED** | `core/`: `cargo fmt --check`, `cargo clippy -D warnings`, **41** Rust tests (TLS 1.3 TOFU, HMAC UDP auth, `306,000B`/`306,001B` 12-bit keyframes, race-free handle registry).<br>`android-tv/`: **39** Gradle unit tests (`:tv-core` 27, `:tv-web` 7, `:app` 5), **10** `web-admin` Node tests, `:app:lintDebug` (0 errors, 0 `LeanbackUsesWifi`), headless Chrome live Ktor E2E (clear broadcast override, 2-tab sync `< 1s`, immediate WS close on password change, `>= 44×44px` touch targets at `390px`).<br>`macos/`: **73** Swift tests (incl. all 4 `testReview*` regression tests), Universal `x86_64+arm64` Developer ID signed `dist/QuickScreen-macOS-1.0.0.dmg` (`hdiutil verify` + `codesign --verify --deep --strict`).<br>**Live Android 14 TV Emulator (`emulator-5554`)**: `UxPlay` `_airplay._tcp`/`_raop._tcp` live on `:5000`, `QuickScreenCoreJNI` TLS 1.3 live on `:9870`, macOS VideoToolbox H.264 `CSD`+IDR + 48kHz PCM16 cast → `CASTING_QSD` + `LowLatencySurfaceDecoder` (`1280×720`) + `LowLatencyAudioSink` → `POST /api/v1/session/disconnect` → `IDLE` in `< 1s` (`55ms`) + TOFU reconnect. |
| **待实体硬件验收** (Physical Hardware Acceptance) | **PENDING** | Physical ARM64/32-bit Android TVs & boxes, physical Apple Silicon / Intel Macs, and physical iPhone/iPad AirPlay acceptance remain pending prior to meeting-room pilot / public release: glass-to-glass latency (`P50 <= 25ms`, `P95 <= 35ms`), 2h A/V drift, 24h 1GB box RSS (`<= 120MB`), real iPhone mirroring/HLS/RAOP & cross-engine preemption, 3m QR scan & IR/BT remote UX, release-keystore TV APK signing & OTA upgrade, and clean-Mac notarized DMG install. Tracked in **[docs/review-v1/device-checklist.md](docs/review-v1/device-checklist.md)**. |

---

## Architecture & Repository Layout

```text
quickscreen/
├── core/               # Rust cross-platform protocol core (quickscreen-core, MIT OR Apache-2.0)
│   ├── crates/quickscreen-core/
│   └── include/quickscreen_core.h   # C-ABI header for Swift & Android JNI
├── android-tv/         # Android TV / TV Box app + Ktor Web Admin + H5 SPA (GPL-3.0-or-later)
│   ├── tv-core/        # Config schema, Quick-Connect Code, CastSessionCoordinator, .qsbackup.zip, APK validator
│   ├── tv-web/         # Embedded Ktor CIO HTTP & WebSocket server
│   ├── web-admin/      # Responsive Mobile Web Admin H5 SPA + Node tests
│   └── app/            # Jetpack Compose TV UI, MediaCodec, AudioTrack, ExoPlayer, CMake/JNI
├── macos/              # Native macOS 14.2+ Swift 6 client (MIT OR Apache-2.0)
│   ├── Sources/QuickScreenKit/      # QuickConnectResolver, Bonjour registry, CastController (15s grace)
│   ├── Sources/QuickScreenSystem/   # CGVirtualDisplay, ScreenCaptureKit+VideoToolbox, CATapDescription
│   ├── Sources/CoreBridge/          # Swift <-> Rust quickscreen-core FFI + wire protocol
│   └── Sources/QuickScreenApp/      # Main Window (760x520pt) + MenuBarExtra Popover
├── docs/               # Full product, architecture, protocol/API, and roadmap specs
├── prototype/          # Interactive standalone HTML multi-device design prototype
└── scripts/
    ├── verify-phase1.sh             # Full Phase 1 build, test, and cross-platform E2E audit script
    └── e2e-interop.sh               # Live localhost socket/FFI/JNI cross-platform interop checks
```

### Default Network Ports

| Service | Protocol / Port | Notes |
| :--- | :--- | :--- |
| `QuickScreen Direct` Control & TCP Media Fallback | TCP `9870` | Unified `[0x24][channel:u8][len:u32 BE][payload]` framing |
| `QuickScreen Direct` Low-Latency Media | UDP `9871` | 16-byte Big-Endian `0xA1` header, `<= 1200B` MTU, NACK + `FORCE_IDR` |
| Android TV Embedded Mobile Web Admin | HTTP/WS `9980` | QR-code scan SPA + `/api/v1/*` + `/ws/v1/events` |
| Service Discovery | mDNS `_quickscreen._tcp.local.` | Dynamic room-name re-advertisement synced with AirPlay |

---

## Dual-Layer Open-Source Licensing

To remain fully compliant with `UxPlay`'s GPLv3 license on Android TV while keeping the shared protocol core and desktop clients permissively licensed:

| Directory | License | License File(s) |
| :--- | :--- | :--- |
| `core/` (`quickscreen-core`) | `MIT OR Apache-2.0` | [LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE) |
| `macos/` | `MIT OR Apache-2.0` | [LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE) |
| `windows/` (Phase 2) | `MIT OR Apache-2.0` | [LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE) |
| `android-tv/` | `GPL-3.0-or-later` | [android-tv/LICENSE-GPL3](android-tv/LICENSE-GPL3) |

---

## Quick Verification & Build Commands

Run the complete Phase 1 verification suite (Rust core, Android TV JVM/Ktor + Web Admin SPA, macOS SwiftPM + Xcode, and live cross-platform E2E interoperability):

```bash
./scripts/verify-phase1.sh
```

Or run individual platform suites:

```bash
# 1. Rust shared core (unit + integration + FFI tests & release staticlib/dylib)
cd core && cargo test --workspace && cargo build --workspace --release

# 2. Android TV core, Ktor CIO Web/WebSocket server & Web Admin SPA
cd android-tv && ./gradlew test
cd android-tv/web-admin && npm test
# (Set ANDROID_HOME or android-tv/local.properties to include the :app Android TV APK module)

# 3. macOS Swift 6 app (links directly against core/target/release/libquickscreen_core.a)
cd macos && swift test && swift build
cd macos && xcodebuild -project QuickScreen.xcodeproj -scheme QuickScreen -configuration Debug -destination "platform=macOS" CODE_SIGNING_ALLOWED=NO build
```

---

## Documentation

- **[docs/PRD.md](docs/PRD.md)** — **Formal Chinese Product Requirements Document (PRD v1.1)**: complete requirements (`FR-TV` / `FR-WEB` / `FR-MAC` / `FR-WIN` / `FR-IOS`), acceptance criteria, UX typography & app-window privacy isolation specs, exception matrix, NFRs, and milestone delivery status
- [docs/README.md](docs/README.md) — Platform matrix, license boundaries, and all 21 Architecture Decision Records (ADRs)
- [docs/01-product-and-ux-spec.md](docs/01-product-and-ux-spec.md) — Product & UX specification
- [docs/02-system-architecture.md](docs/02-system-architecture.md) — Three-platform system architecture
- [docs/03-protocol-and-api-spec.md](docs/03-protocol-and-api-spec.md) — Wire protocol, 6-char Quick-Connect Code algorithm, Web/WebSocket API & JSON Schema v1
- [docs/04-roadmap-and-build-plan.md](docs/04-roadmap-and-build-plan.md) — Monorepo build pipeline & milestone roadmap
