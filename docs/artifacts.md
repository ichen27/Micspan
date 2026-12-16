# Artifact index

| Artifact | Format | Purpose |
| --- | --- | --- |
| [App](../Sources/Relay) and [package manifest](../Package.swift) | Swift, SwiftPM | Editable sender, receiver and diagnostics |
| [Virtual input](../Driver) | C, property list | Core Audio plug-in, tests, installation contract and third-party notice |
| [Panel preview](panel.png) | PNG | Rendered sender screen with simulated test values |
| [Icon](../Resources/Relay.icns) and [source](../scripts/icon.swift) | ICNS, Swift | Application icon and editable drawing script. Run `swift scripts/icon.swift` to reproduce. |
| [Tests](../Tests/RelayTests) and [probe](../scripts/probe.c) | Swift, C | In-memory generated inputs and actual virtual input check |
| [Measured results](validation.md) | Markdown | Environment, counters, test procedures and limitations |
| [Build](../scripts/build.sh) | Bash | Builds the host architecture app and universal driver in `out/` |

The [0.1.0 preview for Apple silicon](https://github.com/ichen27/Micspan/releases/tag/v0.1.0) is ad-hoc signed for local use. Building from the source on your own Mac is recommended. The distribution contains the app, driver, driver installation and removal scripts, both licenses, and setup instructions. No pairing key, address, recordings, signing identity or user preferences belong in a distribution.
