# LanWhisk

LanWhisk is a native macOS LAN scanner for seeing which devices are on your network and the identity information they make available.

![The LanWhisk window listing example devices, with the inspector showing one device's identity evidence](docs/screenshot.png)

The screenshot shows made-up example devices, not a real network.

## Install

```sh
brew tap MilosRandelovic/lanwhisk
brew trust MilosRandelovic/lanwhisk
brew install --cask lanwhisk
```

Requires macOS 14 or later. The release is signed and notarized, and carries the provisioning profile that MAC/vendor discovery needs on macOS 27.

## Build from source

Requires macOS 14 or later and Swift 6 with the Xcode command-line tools.

```sh
make app
open LanWhisk.app
```

Optionally copy `LanWhisk.app` into Applications. `make app` creates an ad-hoc signed build for development and CI. For MAC/vendor discovery on macOS 27 a build from source has to be a provisioned build, one signed with a development provisioning profile. `make app-signed` makes it with Xcode, XcodeGen and your own Apple developer team ID in place of the example one:

```sh
make app-signed DEVELOPMENT_TEAM=ABCDE12345
open LanWhisk.app
```

The provisioned build uses automatic provisioning, which can register this Mac with that developer team. See [AGENTS.md Release](AGENTS.md#release) for signing requirements and limitations. Neither build is a notarized distribution; the Homebrew release is.

## Use

Choose your connected Wi-Fi or Ethernet interface, check the IPv4 CIDR range, then click **Scan network**. The suggested range is at most /24; you can expand it up to /22 within the selected interface's subnet. Allow Local Network access when macOS asks. If discovery is blocked, check System Settings → Privacy & Security → Local Network.

Search by name, IP, vendor or service. Select a device to inspect hostnames, MAC vendor, advertised services, model strings and supported hardware fingerprint matches. Save a custom name in the inspector, manage old entries with **Saved names**, or export the complete scan as CSV. Custom names stay in local preferences; scan results are held only in memory. The scanner starts only when asked. IPv4 devices appear while probing runs, with names and Bonjour details filling in during the scan. Stop cancels the work and keeps the results found so far.

| Evidence | Meaning |
| --- | --- |
| Responded | Answered ping during this scan |
| Bonjour | An advertised service was resolved during this scan |
| SSDP | Answered the IPv4 UPnP discovery request during this scan |
| Unconfirmed | macOS remembers this device, but this scan has not confirmed it is reachable |
| This Mac | The selected interface's local address |

Names come from reverse DNS and Bonjour. Vendor names use bundled IEEE registries, with the most specific assigned prefix winning. Vendor registration identifies an adapter's organization, not necessarily the product brand. Locally administered or private MAC addresses have no reliable vendor mapping. Bonjour model strings and service categories describe what the device advertises; LanWhisk does not invent a model for an unidentified device. Supported Apple `_device-info` model IDs are translated into readable hardware names using bundled [Rapid7 Recog](https://github.com/rapid7/recog) fingerprints. The inspector shows the match, source and raw model evidence; search and CSV include them too. These matches rely on what a device advertises and are not verified identities. The bundled database has incomplete coverage, particularly for newer models.

Firewalls, sleeping devices, guest-network isolation, privacy settings and devices that publish no name can limit discovery. IPv4 combines a bounded sweep, neighbor cache, common Bonjour services, reverse DNS and SSDP/UPnP. IPv6 uses the selected interface’s neighbor cache and on-link Bonjour addresses, with targeted probes to discovered addresses; it never sweeps an IPv6 subnet. IPv6-only interfaces are supported, but SSDP collection currently requires IPv4. Addresses with the same MAC are grouped into one row, with other addresses in the inspector and CSV; names alone do not merge devices. SMB/NetBIOS queries and active port scanning are not included. A name saved without a MAC follows an IPv4 address and subnet or an IPv6 address and interface, so DHCP reassignment can change which device it labels.

## Development

```sh
make format
make lint
make test
make coverage
make app
```

`make coverage` is `make test` with the minimum coverage percentages set in `scripts/coverage.sh` enforced; CI runs it with `make lint` and `make app`. See [AGENTS.md](AGENTS.md) for architecture, invariants and validation boundaries. Tests use fixtures and local subprocesses rather than the real LAN. Visual verification and live-network testing remain manual.

Every push to `main` starts the release workflow. It works out the next version from the semver labels of the pull requests merged since the last release: `semver:major`, `semver:minor`, `semver:patch`, or `semver:none` for a change that ships nothing; a pull request with no semver label counts as minor. When one of them ships something, the workflow builds a signed and notarized release artifact and creates the GitHub release, with the lines `CHANGELOG.md` gained since the last one as its notes, then opens an update for the [Homebrew cask](https://github.com/MilosRandelovic/homebrew-lanwhisk/blob/main/Casks/lanwhisk.rb). Publishing requires the configured signing credentials; local builds remain ad-hoc signed or development-provisioned.

## Identification data

The bundled vendor mappings come from the [IEEE Registration Authority](https://standards.ieee.org/products-programs/regauth/), specifically its [MA-L](https://standards-oui.ieee.org/oui/oui.csv), [MA-M](https://standards-oui.ieee.org/oui28/mam.csv), and [MA-S](https://standards-oui.ieee.org/oui36/oui36.csv) registries. Organization names belong to their respective holders. Refresh the data explicitly when needed:

```sh
make vendors
```

The bundled Recog database is distributed under BSD-2-Clause. Its [provenance](Sources/LanWhiskCore/Resources/Recog-SOURCE.txt) and [licence notice](Sources/LanWhiskCore/Resources/Recog-LICENSE.txt) are included in the app. Maintenance instructions live in [AGENTS.md Contracts and fixtures](AGENTS.md#contracts-and-fixtures).

Scans and `make app` work without downloading registries, a cloud service, an account or a third-party runtime package. `make app-signed` contacts Apple for provisioning when needed. Local discovery works with both identification providers off. Fingerbank is the only optional cloud identification path described below.

## Identification settings

Open **Identification settings** in the toolbar. Recog is enabled by default and can be switched off independently. Turning it off removes its matches while retaining raw Bonjour evidence; turning it back on takes effect during a new scan.

Fingerbank is off by default. Obtain your own [Fingerbank API key](https://api.fingerbank.org/login_landing), save it in the app’s secure key field, and enable the explicit data-sharing switch. The key is stored in a dedicated, non-synchronizing macOS Keychain item; it is never saved in preferences or exports. Scan again to use it. Changing the key, switching Fingerbank off or stopping a scan cancels pending identification; disabling it removes its displayed results. Deleting the key also switches it off. Your account’s limits apply, and errors appear in the scan status and settings.

When enabled, scans send available MAC addresses, hostnames, up to five Bonjour service types and up to five SSDP server strings directly to Fingerbank over HTTPS. Fingerbank also sees your public IP. Custom names, local IP addresses and UPnP friendly names are excluded from the request body. [Fingerbank’s usage documentation](https://www.fingerbank.org/usage/) says unknown attribute combinations are added to its database. Enable this only for networks whose device data you intend to share. No DHCP capture or target HTTP User-Agent inference is performed; the scanner’s own traffic would not identify another device.

The identification column, inspector, search and CSV include attributed Fingerbank results. Its score is a provider confidence score, not a calibrated probability or verified identity. Empty matches are normal when available evidence is sparse. The client bounds responses, keeps a short in-memory cache, applies conservative local request budgets, stops on provider errors and never automatically retries. Recog, IEEE vendor evidence, raw advertisements and custom names remain separate.

## License

MIT — see [LICENSE](LICENSE). The bundled Recog database keeps its own BSD-2-Clause licence, described under [Identification data](#identification-data).
