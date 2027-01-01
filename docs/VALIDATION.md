# Validation

## CI and release automation (4 November 2026)

- **CI wall time:** 11.5 minutes for an app PR with every suite passing (run 41894877703), down from 16–25 minutes. Docs-only PRs run lint alone.
  - Release builds with a warm compilation cache: iOS 58 s and macOS 33 s, down from about 230 s each.
  - Debug test builds: about 1 minute, once the simulator boots after the build instead of during it. A concurrent boot stalled xcodebuild's startup by 260–300 s on the 3-core runner.
- **UI tests off the PR path:** most of their roughly 11 minutes is XCUITest snapshotting the accessibility tree on the 3-core runner (single element lookups take 20–31 s), on top of a 2-minute simulator boot. They now run on pushes to main and on the release PR, which leaves about 7 minutes for an app PR.
- **Unit tests without a simulator:** the playback tests themselves run in about 10 s. A freshly booted simulator's first-boot work saturates the 3-core runner: `xcodebuild -version` went from 0 s to 66 s after boot. The 16 playback engine tests now run natively on macOS on PRs (0.4 min locally). The 18 iOS-only remote media tests run with the UI tests in one simulator job on main and the release PR.
- **Simulator choice:** the newest runtime on the runner offered an "iPhone Duo". Two UI tests failed there deterministically (no tab bar in its wide layout), so tests now run on a standard iPhone.
- **Flaky tests:** `invalidDownloadsRemainRetryableAndNeverBecomeOfflineMusic` and `legacyDownloadsRemainPlayableUntilValidatedReplacement` timed out under CI load in one run (fixed 5–10 s polling around a background URLSession) and passed in others. They are to be fixed separately.
- **Tooling tests:** 32 tests cover:
  - change classification and simulator choice
  - flaky-test detection, checked against a real retried xcresult
  - archive version checks, including against real local archives
  - JWT signing, verified with OpenSSL
  - release notes, build-number reservation, provisioning-profile choice, and export options
- **Lint:** the full lint job passed in an Ubuntu 24.04 container with the pinned tools. actionlint and zizmor (including the `auditor` persona) report no findings.
- **Not yet exercised end to end:** signed delivery (TestFlight upload, Beta App Review submission, Developer ID notarization). It needs the one-time setup in [release maintenance](RELEASING.md#one-time-setup); the first internal build after merge is the end-to-end test.

## Open-source preparation (23 September 2026)

- Core: 26 tests passed, including HTTPS defaults for hostnames with explicit ports.
- Release tooling: 3 tests passed for idempotent build reservation, preserving manual increases, and invalid-number rejection.
- Unsigned macOS and iOS Simulator Release builds passed with the bootstrapped SendspinKit dependency, including from a fresh clone with no local signing configuration or vendor snapshot. Project generation and builds left the generated project and package locks unchanged. License/notice resources were verified in the Mac app bundle.
- Release interoperability fixture: encrypted handshake, account-style PSK pairing, stored trust, and paired reconnect passed against aiosendspin 9.1.1.
- iOS simulator: 9 playback tests and 3 UI tests passed.
- Background artwork/system Now Playing regression passed.
- SwiftFormat, focused SwiftLint rules, actionlint, metadata validation, and secret scanning passed. Publishable history and eligible working files contained no detected secrets. An exact declaration-only Gitleaks exception covers upstream patch context; it does not suppress key values.
- Local checkpoint refs were also inspected: scanner findings were upstream Swift type declarations and public cryptographic test vectors. These internal refs are not release branches; publish main normally, not with a mirror push.

GitHub-hosted workflows require the repository to be created and Actions enabled; local checks do not establish that remote workflows have run. Physical-device audio, notarization, and store submission remain manual.

## Distribution preparation (23 September 2026)

- Signed Release archives succeeded for generic macOS (arm64 + x86_64) and generic iOS destinations with Xcode 27, bundle ID `com.lemonyclick.music-assistant-one`, and the maintainer development team.
- Mac Developer ID export succeeded. Deep/strict signature verification passed, including embedded FLAC and ogg frameworks; the signature includes hardened runtime, sandbox/network access, and the provisioned private Keychain group, with no debug entitlement.
- iOS App Store Connect export produced an Apple Distribution-signed IPA. Deep/strict signature verification passed; `get-task-allow` is false and the bundle/team identifiers match.
- The app privacy manifest is present in the Mac archive. Plist validation passed for the manifest and both export-option files.
- Fixed the icon generator to emit an opaque 1024 × 1024 iOS icon (no alpha channel), retaining macOS transparency. Regenerated the asset and rebuilt the archives.
- The pinned SendspinKit version failed Release compilation because two production pairing paths referenced a DEBUG-only scalar override. The compatibility patch provides a nil override in Release, preserving fresh random scalars. All 813 upstream tests passed; SwiftLint strict validation passed for the modified source file.
- Core tests passed (9 tests). The Integration package resolves the same bootstrapped dependency as the app.
- iOS compilation reports pre-existing SendspinKit warnings about nonisolated access to UIDevice properties; no compiler errors. AppIntents metadata extraction is skipped because the app does not use AppIntents.

These checks do not establish notarization acceptance, App Store upload/validation, review approval, or physical-device runtime behavior. The signed Mac Release app still needs live sign-in/pairing persistence and playback checks. See [distribution instructions](DISTRIBUTION.md). Artifacts and logs are local under `artifacts/release/` and ignored by Git.

Executed on 23 September 2026 with Xcode 27, Swift 6.4, and macOS 27.2.

| Check | Result |
| --- | --- |
| Core protocol/model suite | 9 tests passed, including parameterized address cases, authenticated WebSocket exchange, reconnect, cancellation, partial results, and events |
| macOS development build | Passed; ad-hoc signature and embedded frameworks verified |
| iPhone simulator UI | Onboarding and library/Now Playing tests passed in light and dark appearances |
| iPad simulator UI | Onboarding and library/Now Playing tests passed |
| Sendspin interoperability | Encrypted handshake, PSK pairing, trust record creation in the test store, and paired reconnect passed against aiosendspin 9.1.1 |
| System artwork regression | 64 background requests and publication through MPNowPlayingInfoCenter passed |
| Live Music Assistant 2.10.1 | Sign-in and library access confirmed; user confirmed local player enable and audible playback |
| Sustained local playback | User confirmed playback continues without crashing after the artwork fix |
| macOS UI automation | Redesign checks passed: in-window Now Playing, preserved library filter, search categories, and stable player position |

The initial live playback attempt crashed when MediaPlayer invoked an artwork provider on its background queue. The provider inherited MainActor from its construction site. The fix constructs it in a nonisolated helper; system remote-command callbacks explicitly use Sendable closures and hop to MainActor for app state. The regression check exercises the actual artwork helper from a background queue and publishes it through the system framework.

Simulator UI tests use explicit synthetic preview data. They do not establish live audio, AirPlay routing, background playback, lock-screen controls, or synchronized groups. These still need physical-device and live-server checks. Dedicated CarPlay browsing is not implemented or entitled.

## Repeat the checks

Run `swift test --package-path Core`. App build and simulator UI-test commands are in the root README.

For the artwork crash regression, on macOS:

```sh
xcrun swiftc -swift-version 6 -parse-as-library \
  App/Services/SystemMediaArtwork.swift scripts/check-system-artwork.swift \
  -o /tmp/ma-one-artwork-check
/tmp/ma-one-artwork-check
```

For the real Sendspin protocol check, start the loopback fixture in one terminal:

```sh
uv run --python 3.12 --with 'aiosendspin[server]==9.1.1' scripts/sendspin-fixture.py
```

It prints a loopback URL with a dynamically allocated port. In another terminal, substitute that URL:

```sh
swift run --package-path Integration SendspinInterop http://127.0.0.1:PORT
```

Stop the fixture with Control-C. It uses ephemeral identities and has no access to the production account. This test verifies protocol compatibility, not audible output.

Mac development builds use the login Keychain. Distribution builds and physical iOS devices require appropriate signing/provisioning for the data-protection Keychain. Build into a separate derived-data directory before replacing a running app, to avoid invalidating its code signature while it is in use.

## UI redesign validation

The September 23 redesign was built for macOS and iOS Simulator with Xcode 27. Core tests passed (9 tests). UI automation uses synthetic `--demo` data and does not send playback commands to a real server.

- macOS: 3 UI tests passed. Verified opening/closing Now Playing with no sheet, one connection settings button, keeping a Songs filter after returning from Now Playing, filtering search results, recovering from an empty category, and identical mini-player vertical position before and after a search.
- iPhone 18 Pro, iOS 27: onboarding and Library/Now Playing passed; the search test passed after correcting the test gesture to drag the visible category chips instead of the navigation bar. Checked dark appearance and the always-visible search field.
- iPad Pro 13-inch (M5), iOS 27: all 3 UI tests passed in light appearance, including onboarding, Library/Now Playing, and search filtering.
- Visual inspection covered artwork placeholders, album title wrapping, search browse/results, native mobile presentations, the Mac queue panel, and the Mac window at 980 × 650 and its 760 × 560 minimum. Small-window playback received reduced artwork sizing and spacing.

The final album-grid alignment adjustment was build-checked on both platforms. Live server playback, physical-device audio, VoiceOver narration, and every Dynamic Type size were not revalidated during this UI pass. Existing pagination limits remain unchanged; see [design notes](DESIGN.md).

UI screenshots are attached to the local XCTest result bundles. The Mac UI tests use `click()`; mobile uses `tap()`. A horizontal search-filter test drags within the visible chips because SwiftUI's scroll-view accessibility frame also includes the area under the navigation bar.

## Collection browsing and music actions (27 September 2026)

- `make check`: formatting, SwiftLint, workflow/metadata checks, 39 Core tests, and 3 tooling tests passed. New queue-order tests cover insertion boundaries, no-op moves, repeated songs with distinct queue-entry IDs, and excluding the current song/history.
- iPhone 18 Pro / iOS 27: 6 UI tests and 11 playback tests passed. The live review-account test was skipped because review-server credentials were not supplied. A further focused run passed playlist selection from collection details, Now Playing, and the nested Playing Next sheet.
- Simulator testing found and fixed multiple collection links sharing one List row. The Library home grid now has independent navigation targets. Settings was visually inspected in the shared device panel.
- Unsigned macOS and iOS Simulator Release builds passed. macOS UI automation could not bootstrap: its test runner was killed before establishing a connection, so this does not establish a Mac UI test pass.
- Live-server writes (queue replacement/insertion/reordering, favorites, and playlist additions) still need a connected-server smoke test. Command names and arguments follow the [Music Assistant frontend API](https://github.com/music-assistant/frontend/blob/main/src/plugins/api/index.ts). Preview mode remains non-networked and does not save these changes.

For a live smoke test, use an editable playlist and an expendable playback queue. Confirm Play replaces the queue, Play Next preserves the current song and inserts immediately after it, and Add to Queue appends. Drag upcoming songs in both directions, including repeated copies of one song; verify the order in another client. Switch speakers during an edit and test a rejected move/disconnection. Check favorite add/remove and adding songs or a collection to a playlist, including provider-owned read-only playlists and collections/queues longer than 100 entries.


## Independent playback and downloads (October 20, 2026)

Implemented a persistent device queue, native AVQueuePlayer playback, validated background downloads, Wi-Fi listening cache, offline collection metadata/artwork, and automatic Sendspin fallback through one This Device destination. The optional Music Assistant One Audio provider runs inside a user-managed Music Assistant server; building this repository does not install it.

Automated validation for this change:

- `make check`: formatting, SwiftLint, workflow/repository checks, 48 core behavior/transport tests, three release-tooling tests, and eight companion HTTP tests passed. The additional server adapter test skips when its external source/dependencies are absent.
- Companion interop: all nine tests passed with the actual Music Assistant 2.10.1 source, models, and FFmpeg helper. The adapter generated and inspected a complete seekable FLAC from deterministic PCM.
- All 17 iOS playback tests passed. They exercise real HTTP downloads and native FLAC decoding, reject invalid audio, cover pause/resume and completion races, serialize rapid network-preference changes, restore a paused seek position, advance offline queues past streaming-only entries, and finish offline albums without a spurious network error. Existing remote command/artwork tests remain included.
- Unsigned Release builds passed for macOS and iOS Simulator. Seven iPhone UI regressions passed, covering Downloaded discovery/search/settings, existing collection/playlist actions, player selection, onboarding, and Now Playing. One live-account test was skipped because credentials were not supplied.
- Encrypted Sendspin handshake, account pairing, and paired reconnect passed. The system artwork threading regression and repository secret scans passed.

A dedicated iPhone Simulator was opened in the shared device panel. The Downloaded empty state was inspected visually and through its accessibility tree. Native iOS controls retain Dynamic Type, search, labeled download actions, and 44-point transport targets. The live review-account UI test requires separately supplied credentials and is not covered by fixture-based validation.

Release acceptance still requires the companion installed on the actual server revision, each intended music provider, physical iPhone/iPad background transfers after suspension/relaunch, Lock Screen commands, interruptions, AirPlay/headphone changes, grouping while audio is playing, Listen Separately, provider limits, and loss of the home network while cellular remains connected. Simulator decoding and deterministic server interop do not establish those physical/server behaviors. No production server was modified and nothing was uploaded or deployed.

## Interface polish (October 21, 2026)

Redesigned Downloaded, Search, Settings, onboarding, Now Playing, Queue, Players, and album pages using shared components and native patterns. Copy was shortened throughout. Mac settings moved to a tabbed Settings window.

- iPhone 18 Pro / iOS 27: 7 UI tests and 17 playback tests passed; the live review-account test was skipped without credentials. Each screen was inspected in dark and light appearance and at accessibility-large Dynamic Type.
- macOS 27, signed with the local development team: all 8 UI tests passed. Unsigned runners are still killed before bootstrapping. Two harness fixes made the Mac tests reliable:
  - A test-launched app may not open a window until it receives a reopen event, so `launchApp` sends File › New Window when none appears, and passes `-ApplePersistenceIgnoreState YES`.
  - Mac menus are queried as menu buttons and menu items.
- Mac testing found a pre-existing bug, also present before this pass: pushing an album or playlist page replaced the detail column and removed the floating mini player. The player and its scroll margin now belong to the split view.
- `make lint`, `make test` (48 core tests plus tooling and companion tests), and unsigned Release builds for macOS and iOS Simulator passed.
- On the iOS 27 simulator, the search-role tab doesn't present its own search field even with `.searchable` on the `TabView`, so the field stays pinned in the navigation bar.
- Not revalidated: live-server playback, physical devices, and VoiceOver narration.

## Playback reliability and controls, on device (November 3, 2026)

Validated on a physical iPhone 17 (iOS 27) against a live Music Assistant 2.10.9 server running the protocol 3 companion image, with Tidal and Samba providers. A Mac running Music Assistant One acted as a remote Sendspin player.

- Startup, skipping, Airplane Mode look-ahead, capability-driven volume, Library Play/Shuffle, sorting, the accent setting, and the Settings server row behaved as intended.
- Scrubbing on This Device and on the remote Sendspin player works, including near the end of a song. Field traces (the opt-in `PlaybackDiagnostics` user default) found three defects that automated tests had missed: a native `Slider` ending and restarting its drag whenever a speaker rebuilt its stream (one drag sent a dozen seeks), the Now Playing sheet claiming drags, and AVFoundation seeking native FLAC files to the wrong audio while reporting the requested time. The scrubber now owns its gesture, and complete files are FLAC in MP4.
- The audible seek probe (`scripts/playback-research/seek-accuracy`) measures decoded audio, not the reported clock: native FLAC hit 2 of 5 targets, FLAC in MP4 all 5.
- Open: on iOS 27, Lock Screen artwork and controls for a remote Sendspin player failed on device (title only; commands did nothing). Addressed on January 1, 2027, below; not yet confirmed on a device. Not revalidated: AirPlay routes, interruption recovery (calls, Siri), and long drives with real cellular dead zones.

## CarPlay (January 1, 2027)

- The controller ran inside the app on the iPhone 18 Pro simulator with a stand-in for the car's interface, against the review server: all four tabs, covers, album, artist and song lists, Play and Shuffle, Playing Next, and the five-page depth limit. With no connection, each tab explained what still works.
- **Open:** how it looks on a car's screen, steering-wheel and knob input, and launching without the iPhone window. They need the simulator's CarPlay display or, once Apple approves the entitlement, a car.

## Sign-in, addresses, and remote artwork (January 1, 2027)

Exercised on iPhone 18 Pro and iPad Pro simulators against the seeded Music Assistant 2.11.3 review server.

- Signing in replaced the short sign-in session with a one-year token and revoked the session. Revoking the token on the server showed **Sign In Again** with the server and username filled in; a wrong password was explained, and signing in again kept the queue and downloads. Signing out revoked the token.
- With the usual address cut off, the app reconnected through the away address. Repeated cold launches exposed a race between the first connection and the foreground refresh that could leave the app offline until **Retry**; six of six launches connected after the fix.
- The iPad, made available to other devices, was played to and skipped from the iPhone. Artwork appeared in the mini player, Now Playing, and the queue on both.
- HTTP to private, Tailscale (`100.64.0.0/10`, `ts.net`), `.lan`, and `.home.arpa` addresses is allowed by App Transport Security; other hosts need HTTPS.
- Simulator tests cover the shared artwork, command relay, and expiry. **Open:** the system never presents remote media sessions in the simulator, so Lock Screen artwork and controls for speakers still need a physical iPhone on iOS 27, with the app in the foreground, suspended, and with and without an away address.

## Music Assistant 2.11.3 (December 31, 2026)

Moved the supported server from Music Assistant 2.10.9 to 2.11.3.

- API schema moved from 65 to 133; the server still accepts clients from schema 28. Library sort keys, recommendation shelves, and sign-in were exercised against the seeded review server. The server now rejects unknown `order_by` keys; every key the app sends is accepted.
- `aiosendspin` moved from 10.2.1 to 14.0.0. Encrypted handshake, PSK pairing, and paired reconnect passed with the fixture on 14.0.0, as a legacy client.
- `make test-server-image` and `make test-review-image` on arm64 passed.
- Music Assistant 2.11 only reads local files from a known storage location, which stalled the review server's seeding. The samples folder is now registered before the server starts, and the seeder stops on a rejected setup form instead of resubmitting it.
- Not run locally: the amd64 image and live providers against a real 2.11.3 server.

## Music Assistant 2.10.9 (November 3, 2026)

Moved the supported server from Music Assistant 2.10.7 to 2.10.9.

- Upstream comparison of the official images: API schema 65 and all 189 WebSocket commands are unchanged. The webserver, auth middleware, and plugin model are unchanged. Stream changes are internal fixes (superseded flow streams no longer book a stopped item as finished; redirected HLS master playlists; ICY placeholder artwork). The Sendspin provider keeps **Allow legacy clients**.
- `aiosendspin` moved from 10.2.0 to 10.2.1. Encrypted handshake, PSK pairing, and paired reconnect passed with the fixture on 10.2.1.
- `make test-server-image` on arm64: all 16 companion tests passed inside the 2.10.9 image, including the adapter test with the server's own models and FFmpeg (realtime first segment 1.295 s).
- Not run locally: the amd64 image and live providers against a real 2.10.9 server.

## Music Assistant 2.10.7 and server image (October 21, 2026)

Moved the supported server from Music Assistant 2.10.1 to 2.10.7 and added a published server image: the official image plus the Music Assistant One provider.

- Upstream comparison, 2.10.1 to 2.10.7: API schema 65 and the 188 WebSocket commands are unchanged. Two commands gained optional parameters. The provider's server APIs (auth middleware, dynamic routes, stream details, media stream, FFmpeg, plugin model) keep their signatures. Stream routes are unchanged.
- The bundled `aiosendspin` moved from 9.1.1 to 10.2.0. With the fixture ported to 10.2.0, encrypted handshake, PSK pairing, and paired reconnect passed on repeated runs. The server reports the pinned SendspinKit as a noncompliant legacy client and rejects it at `client/hello` when legacy clients are disallowed. See [dependency maintenance](DEPENDENCIES.md).
- `make test-server-image` on arm64 (OrbStack): the provider imported from the installed image, and all nine companion tests passed inside the image. These included the adapter test with the server's own models and FFmpeg. A fresh server from the unchanged entrypoint reported 2.10.7, accepted first-run setup, and added **Music Assistant One Audio** through `config/providers/setup`. `/one/v1/capabilities` rejected an unauthenticated request and answered version 1 with a token. The same test fails against the plain upstream image.
- `make check`, `make secrets`, actionlint, and an unsigned macOS Release build passed.
- Not run locally: the amd64 image, the multi-platform push, and the attestation. CI and the release workflow cover them on GitHub. Live playback and downloads against a real 2.10.7 server with real providers still need validation before release.

## Playback latency (October 21, 2026)

- The reproducible [native cold-start benchmark](PLAYBACK.md#playback-latency-benchmark) compared the working tree with `39d2891d16c1`. Three trials per version reduced median time to advancing AVFoundation playback from 5.938 to 2.056 seconds (65.4%). A subsequent five-run check with render slots reset between trials had a 2.086-second median. Sources were synthetic realtime PCM over loopback HTTP; no user credentials or live speaker queues were used.
- The real FFmpeg encoder published its first segment in about 1.3 seconds, versus 4.889 seconds before tuning. A full progressive song completed through native AVFoundation without an error or a stall.
- iOS 27 Simulator: 22 playback tests passed. New regressions cover prepared Next without another resolution, retaining the successor through queue edits, concurrent current/next cache requests before either file completes, cancellation deduplication, position updates after seeking, and slow artwork staying off audio preparation. The prepared skip took approximately 31 ms with a simulated 250 ms resolve response. The UI suite ran nine tests: eight passed and the credential-dependent live-account test was skipped.
- `make test-server-image` passed on arm64 with 16 tests, including the real Music Assistant adapter, a realtime first-segment deadline, and byte-for-byte decoding of 24-bit/192 kHz FLAC. A fresh server accepted the provider and required authentication for capabilities.
- Core: 49 tests passed. Tooling: five tests passed. Formatting, SwiftLint, workflow/metadata validation, repository generation, and secret scans passed. Encrypted Sendspin handshake, account pairing, and reconnect passed against the pinned server protocol. Unsigned macOS (arm64/x86_64) and iOS Simulator Release builds passed.
- The live endpoint answered unauthenticated capability requests with 401 in approximately 76 ms; authenticated provider playback was not exercised there. Physical audio-output timing, cellular/AirPlay behavior, and synchronized speakers still require device acceptance. The updated server image was built and tested locally; it was not deployed to the user's server.

