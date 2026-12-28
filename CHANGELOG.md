# Changelog

Grouped by the day each pull request was opened, in New Zealand time, newest first; 1.0.0 is grouped by version. Each later release on GitHub lists the entries it shipped.

## 1.0.0

First release.

- Add a native macOS LAN scanner that starts only on request and is bounded to a /22 inside the selected interface's subnet.
- Discover IPv4 devices with a ping sweep, the neighbor cache, reverse DNS, Bonjour and SSDP/UPnP, showing devices while the scan runs and keeping partial results on stop.
- Discover IPv6 devices from the neighbor cache and Bonjour addresses with targeted probes, without sweeping a subnet.
- Identify devices with bundled IEEE vendor registries and Rapid7 Recog Bonjour fingerprints, both offline.
- Add optional Fingerbank identification, off by default, using the user's own API key stored in the Keychain.
- Add custom device names that follow MAC addresses, a saved-names manager, search and CSV export.
- Publish a signed and notarized build through a Homebrew cask, carrying the provisioning profile that MAC and vendor discovery needs on macOS 27.
