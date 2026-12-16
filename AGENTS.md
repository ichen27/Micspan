# Micspan

Native macOS microphone forwarding. SwiftPM builds the Relay executable from Sources/Relay. Controls owns main-thread microphone permission and lifecycle. Link serializes the authenticated connection, pacing and status. Playout and Wire isolate sample handling and packet validation. Driver is a distinct, real-time-safe Core Audio plug-in that accepts only loopback packets. Preserve its upstream license.

## Shipping decisions

December 15, 2026. Native apps only. Public GitHub repository under ichen27 with MIT license. No social announcements. Use Micspan as the app, input and repository name. The internal MicRelay identifiers preserve pairing and driver compatibility.

## Work and validation

Use a Mac with Xcode and the macOS SDK, a focused feature branch and the existing identity of the repository owner. Read README.md and docs/validation.md. Run `bash ci/run.sh` before opening a PR. Keep hosted tests read-only and run driver installation and real microphone checks only on trusted machines. Do not expose pairing data or sample personal audio. Keep microphone activation explicit and fail closed after an interrupted connection. Never add blocking work to the driver callback.

Push feature commits and open a pull request with validation and risks. Review the diff, await current required checks and reviews, and merge only when authorized. Verify the resulting default branch and synchronize the checkout. Keep product documentation and docs/artifacts.md current.
