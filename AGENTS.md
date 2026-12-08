# LanWhisk

## Role

LanWhisk is a native macOS IPv4/IPv6 LAN scanner with device identification and user-assigned names.

## Architecture

`LanWhiskCore` owns pure address validation, discovery orchestration, parsers, identity data, aliases and CSV formatting. `LanWhiskSystem` depends on Core and owns macOS interface enumeration, native route-table snapshots and bounded subprocesses. The `LanWhiskApplication` target depends on both and owns the injected application model, preferences, main-run-loop Bonjour delegates and the SwiftUI views. The `LanWhisk` executable is a thin launcher: the `App` scene and the assembly of live dependencies, nothing a test needs. Core never imports the live system layer, so its tests must explicitly inject a scan client.

The ad-hoc build, the provisioned build and the release build are defined under [Release](#release). `LanWhiskTooling` holds maintenance logic (vendor registry refresh, provisioned-build and release-build verification, and the `lanwhisk-tool` commands with their exit statuses and their checks on subprocess and download results) and depends on nothing, so it can never pull app code into a maintenance command's decisions. The `lanwhisk-tool` executable is its thin launcher: it starts a subprocess through `LanWhiskSystem`'s `CommandRunner`, performs a download through its `BoundedHTTP` and exits with the status the library returns. Nothing compiles either launcher into a test, so only review holds that each launcher stays thin and decides nothing. The tool stays out of the app because `LanWhiskTooling` has no library product for `project.yml` to link and `assemble_bundle`, the function in `scripts/common.sh` that lays out the bundle of the ad-hoc and release builds, copies one binary; no test asserts that the tool is absent from the bundle.

Tests import the libraries only. What holds that: the test target's dependency list in `Package.swift` names libraries and no executable, and both `make test` and `make coverage` pass `--explicit-target-dependency-import-check error`. SwiftPM's older `native` build system compiles an import of an undeclared target unless that flag is given; its `swiftbuild` build system fails such an import with or without it.

## Safety invariants

- Scans start only from a user action. Range validation runs before any probe and permits at most /22 inside a connected interface subnet, because an accidental broad scan can overload the network.
- Pass executable paths and argument arrays to `Process`; never interpolate discovery data into a shell. `CommandRunner` owns output limits, timeout, kill and reap before returning, and cancellation for the app's callers. `lanwhisk-tool verify-signing` and `verify-release`, the tool's only commands that start a subprocess, run `/usr/bin/codesign` and `/usr/bin/security` through the same runner with standard error kept apart, because they parse their standard output and `codesign` writes to both streams. Not run through `CommandRunner`: the tests' own script helper, `ScriptFixture.bash` in `Tests/LanWhiskTests/ScriptFixture.swift`, which starts `bash` with no timeout, and `scripts/make-icon.swift`, which runs `/usr/bin/iconutil` on a fixed argument list in every build with no timeout, so a hung `iconutil` hangs the build, never the app. Nothing checks that no other caller is added.
- Tests use injected HTTP sessions, UDP exchanges, Keychain functions and clients or temporary subprocess fixtures and permit `LiveScanClient` only with fixture `CommandExecuting`; they never execute live network commands, enumerate real interfaces, browse real Bonjour, or read real preferences, because validation must not contact the home LAN or user state.
- Main-actor Bonjour delegates use preconcurrency conformances because Foundation's delegate protocols predate Swift isolation. Browsers are created on the main actor and use their default main run loop. Preserve that scheduling invariant.
- A neighbor-cache record alone is never proof of current reachability. Locally administered MAC addresses never receive guessed vendor names. A service category, advertised model or Recog model match is evidence, not a verified hardware identity.

## Behaviour

Whether a scan may start and whether results may be exported are properties of the application model (`canStartScan`, `canExport`). The Scan menu's Start scan and Export items, the window's Export button, its empty-state Scan button and `scan()` itself ask them. `export()` does not ask, because it opens a save panel and a test could not see it refuse without opening one. No test can read a control's disabled state, so only review holds that the menu items and buttons ask. The Scan/Stop button beside the interface picker and the IPv4 range field keep rules of their own, because the button also stops a scan and so stays enabled during one until a stop is requested, and the field depends on the interface having an IPv4 address.

The bundle identifier is `com.milosrandelovic.lanwhisk`. When changing application identity, migrate saved names locally with a backup before launching the replacement; do not retain obsolete product identifiers in shipped code.

Display names preserve usable resolved hostnames; opaque UUID or long hexadecimal hostnames fall back to meaningful advertised service names. Raw hostnames and instance names remain available as evidence. Recog hardware matches are stored alongside each service and never replace a hostname, custom name, raw model or MAC vendor. Only `_device-info._tcp.` model values are matched against the pinned upstream device-info rules; other protocols and OS-version inference are deliberately outside this integration. The inspector, search and CSV expose matches with their source and model evidence, including multiple distinct matches when a host advertises conflicting values. Cast friendly names are read from its `fn` TXT field.

IPv4 discovery combines bounded ping sweeps, the selected interface's native ARP cache, reverse DNS, and common Bonjour service types. IPv4 results are published during probing and name resolution, with Bonjour observations merged as they resolve; slower discovery stages must not hide already found devices. Stop preserves published partial results, rejects subsequent updates, and does not set a completion timestamp. Publishing must retain unresolved rows and respect the current Recog setting. Name edits wait until scanning stops or completes, because partial rows can gain a MAC identity. Final address consolidation preserves selection by mapping it to the surviving device. Bonjour is collected while the scan runs, for at least a brief browse window, and merged only for addresses inside the requested range. IPv6 discovery reads native NDP entries and Bonjour IPv6 addresses, filters them against the selected interface’s prefixes and scope, and probes at most 256 discovered addresses with bounded concurrency. It never enumerates an IPv6 range. IPv6-only interfaces are supported. Cross-family rows merge only when a MAC matches; additional addresses remain visible. Active TCP scanning, SMB/NetBIOS name queries and arbitrary Bonjour types remain outside scope.

Scan results live in memory. User-owned aliases are stored in `UserDefaults` under `deviceNames`, with bounded key/value lengths and capacity enforced by `AliasBook`; they are not an automatically growing cache. Invalid saved aliases are preserved and further writes are refused to avoid erasing recoverable names. Names follow MAC addresses where available; otherwise they follow an IPv4 address within its subnet or an IPv6 address on its interface and the inspector explains the DHCP ambiguity. No network identity data is uploaded unless the user enables Fingerbank. Its independent setting defaults off, while Recog defaults on. Fingerbank sends only normalized MAC, hostname, Bonjour service types and actual SSDP server strings, using the user’s Keychain credential in a Bearer header. Unknown combinations may be retained by the provider; settings disclose that before opt-in. Never include custom names, local IP addresses or the scanner’s own User-Agent as target evidence. Provider results never override aliases or raw evidence. Disabling a provider clears its displayed matches; cancellation, scan generations and key changes reject late Fingerbank results. Credentials use a dedicated non-synchronizing Keychain item, never preferences, logs or exports.

## Contracts and fixtures

The packaged app resolves its data bundle explicitly from `Contents/Resources`, rather than relying on a build-machine resource path.

No other repository consumes a LanWhisk API or fixture. `Resources/Info.plist` declares the Bonjour types used by `BonjourDiscovery`; update both together. `Sources/LanWhiskCore/Resources/vendors.json` bundles IEEE MA-L, MA-M and MA-S mappings; update it explicitly with `make vendors`, which downloads them and replaces the file only when all of them parse. Normal builds do not fetch registries. `Sources/LanWhiskCore/Resources/recog-mdns.xml` is the unmodified Rapid7 Recog Bonjour database; `Recog-SOURCE.txt` pins its upstream commit and path, and `Recog-LICENSE.txt` carries the BSD redistribution notice in the packaged resource bundle. Refresh it manually from that upstream file, update the provenance and rerun the bundled-example tests; do not mix other protocol databases into this matcher. The loader rejects malformed or unsupported hardware rules rather than starting with partial identification.

## Tests

Tests run in parallel, each in its own process, so a fixture owns every path it writes and binds no fixed port.

Core fixtures cover range boundaries, hostname parsing, vendor prefix precedence, private MACs, custom-name bounds, CSV injection prevention, cancellation and partial discovery.

Command-runner tests use shell fixtures, inline or written to temporary directories; their timeout and running-cancellation tests necessarily wait for the fixture process rather than using an injected clock, because they verify the real process is reaped. They never execute a network command.

Application fixtures use injected interfaces, time, Bonjour browsers/services and path-named temporary preferences.

Shell scripts are tested from XCTest where a test can run them: the provisioned build script and the release script run against command stand-ins on a private `PATH`, the release script with a stand-in bundle in place of the assembled one, the coverage check runs on fixture reports, and the ad-hoc build's Info.plist step runs on a temporary file.

The rest of `scripts/build-app.sh` and `assemble_bundle` is exercised only by `make app`.

A test cannot run `scripts/coverage.sh` for real, because the script runs the whole suite, that test included, so a test runs a copy against stand-ins for `swift` and `xcrun` to exercise its choice of test bundle and its missing-input check, and another compares the script's lines that are not comments with a copy kept in the test.

Both workflows are held line for line as well, and so are the test target's dependency list and every Makefile target that a workflow, the Validation block, the README or the release path runs, each with its command, so an edit to any of them is made in the test as well. The release workflow's two shell checks, the refusal of an existing tag and the refusal of a missing secret, are also run by a test from the workflow's own text.

The CI workflow's test runs inside that workflow's own test step, so an edit that lets that step fail without failing the job, or be skipped, is caught by a local `make coverage`, not by CI.

No test signs, notarizes or runs the release workflow, so a release is the first run of those steps against Apple and GitHub.

Tooling fixtures cover registry parsing, a failed refresh leaving the bundled file untouched, signatures and profiles that must fail verification as a provisioned build or as a release, and each `lanwhisk-tool` command through injected subprocess and download results.

Recog fixtures exercise upstream hardware examples, packaged resource lookup, malformed rules, bounded match input, protocol-specific extraction, scan-result propagation, search and CSV evidence.

## Release

The builds: `make app` is the ad-hoc build, `make app-signed` is the provisioned build and `make release` is the release build, the one that ships. `scripts/common.sh` holds the version values all of them read (`SHORT_VERSION`, `BUILD_VERSION`) and the bundle assembly the ad-hoc and release builds share; the provisioned build takes only the version values and lets Xcode assemble its bundle from `project.yml`, so a change to `assemble_bundle` does not reach it.

`Resources/Info.plist` carries build-setting placeholders for the version. The ad-hoc and release builds write the values into their copy; the provisioned build resolves them from settings that only `scripts/build-signed-app.sh` passes to `xcodebuild`, so the generated project built any other way has an empty version.

`make app` assembles an ad-hoc signed local `LanWhisk.app`, including its SwiftPM resource bundle and generated icon. On macOS 27, topology observation needs `com.apple.developer.networking.topology-observation` authorized by an embedded provisioning profile; an ad-hoc signature cannot grant it.

`make app-signed` uses XcodeGen's `project.yml`, the local SwiftPM library products and Xcode automatic development signing for the team named by the required `DEVELOPMENT_TEAM` environment variable, with device registration allowed. No team identifier is committed; the script stops before running anything when the variable is missing. It performs a clean Xcode build because incremental embedding can retain a stale SwiftPM resource bundle. It stages a copy beside the workspace product and verifies the required identification resources, then the signature/profile capability, application identity and expiration through `lanwhisk-tool verify-signing`, before replacing `LanWhisk.app` by rename. If installation fails, cleanup restores the previous bundle; if restoration also fails, it retains the backup at the printed staging path for recovery. This requires an Apple developer account in that team and can contact Apple; it does not publish or notarize. The provisioning profile eventually expires and must be regenerated by rebuilding.

`make release` stops before building when `PROVISIONING_PROFILE` names no file or no Developer ID Application certificate is found, because a release is always signed, provisioned and notarized. It assembles the same bundle as the ad-hoc build, embeds the Developer ID provisioning profile, then signs with the hardened runtime and with the committed entitlements plus the application and team identifiers read from that profile; a restricted entitlement is honoured only beside those two, which Xcode adds to a build it signs. The signature's application and team identifiers are written from the profile, so the script itself compares the team of the certificate that signed with the profile's and stops when they differ. `lanwhisk-tool verify-release` then applies the provisioned build's checks and also requires a profile that provisions all devices, which a Developer ID profile does and a development profile does not. The archive is notarized, the ticket is stapled, and the archive is made again so the download carries the ticket. The cask named by `TAP_CASK` gets the version and that archive's checksum when the file exists; without one the script still succeeds and prints both.

Every push to `main` runs `.github/workflows/release.yml`. It refuses a version whose tag exists, so a change merged to `main` bumps `SHORT_VERSION` and adds that version's heading to `CHANGELOG.md`; a test holds that the changelog's first heading is the current version. A run that fails before the GitHub release is created can be retried; once the release exists its tag does too, so a failed cask pull request is finished by hand. It stops when a signing, provisioning or notarization secret is missing, then runs `make release`, creates the GitHub release with `LanWhisk.zip` and opens a pull request on the `homebrew-lanwhisk` tap with the updated cask. The Developer ID profile in the `MACOS_PROVISION_PROFILE` secret expires and is replaced there. Only a real release shows that Apple grants the topology entitlement to a Developer ID profile and that the notarized app reads the neighbor table.

The app reads native `sysctl` route-table snapshots in its own entitled process, because a subprocess cannot be assumed to have the app's restricted entitlement. Snapshot size, message lengths and interface selection are validated before interpreting link-layer addresses. An empty usable neighbor table is reported as a diagnostic because it may reflect an empty cache or restricted topology access; neither is proof that all devices were discovered. Launch the bundle through `open LanWhisk.app`; do not execute its internal binary to launch the UI. A user performs light/dark visual verification; automated validation does not prove live-network identification or the macOS permission flow.

## Optional identification transports

`BoundedHTTP` uses injected URLSession instances, refuses redirects, bounds declared and streamed bodies, and owns cancellation through a locked per-task delegate. Production sessions are ephemeral with URL cache, cookies and credential storage disabled. Fingerbank uses only its fixed HTTPS endpoint, bounded responses, a short in-memory evidence cache and conservative request budgets. Provider failures stop the current lookup sequence; they never discard local results or trigger automatic retries.

`SSDPDiscovery` binds its IPv4 multicast request to the selected source interface, bounds the receive window and packet count, and filters replies to the requested range. A send rejected with EHOSTUNREACH gets one cancellation-aware retry after 500 ms using a fresh socket; other failures and a failed retry propagate with their operation and OS error. The receive window remains three seconds after a successful send, with at most one successfully sent request. The production SSDP transport records retry decisions through OSLog without addresses or payloads; its orchestration requires injected socket creation, time, sleep and reporting so offline fixtures exercise the same lifecycle without reaching system dependencies. Description GETs require an exact numeric host match to the responder, no credentials or redirects, bounded bodies and concurrency. XML DTDs and entities are rejected. Description fields remain local evidence; only actual SSDP SERVER strings go to Fingerbank. This is discovery and read-only description retrieval, never SOAP control or actuation. Tests inject the UDP exchange and HTTP client and never call the real exchange.

## Validation

```sh
make lint
make coverage
make app
```

`make coverage` runs the whole suite and measures these areas: the core, system and application libraries together, and the tooling library on its own. The launchers and the SwiftUI view files are left out because nothing in a test run instantiates them; the views are named file by file, so a new view file is measured until it is added to the exclusion in `scripts/coverage.sh`. It fails when an area falls below the floors in that script.

These are outside the block. `make app-signed`, which needs Miloš's Apple developer account and can register this Mac with it, and the visual check of the window in light and dark appearance are his to run. `make release` is run by the release workflow, with secrets only the repository holds.
