# Validation

## Automated checks

Use Xcode and its matching macOS SDK. Run `bash ci/run.sh` from a fresh checkout. Swift tests exercise conversion between sample rates, callback boundaries, malformed audio, session isolation, authenticated packets, pairing validation, feedback, replay handling, redundant frames, drift, duplicates, fade-out and bounded buffering. The C tests run in an ordinary process. They use an ephemeral loopback port and simulated HAL readers without installing the driver.

The macOS 15 hosted workflow uses the same check on pull requests, pushes to main and manual dispatch. Installation and real hardware tests stay separate. No credentials or microphone permissions are needed for CI.

## Two-Mac test

Run this only on a trusted pair when the virtual microphone is not in use by a live call or recording. Pair both apps and leave the receiving app running. The probe checks only this project's virtual device by UID. It counts above-threshold samples, positive zero crossings and trailing silence in memory. It never writes recordings.

On the receiving Mac, from a built checkout, run the following commands.

```sh
xcrun clang -Wall -Werror -o out/probe scripts/probe.c -framework CoreAudio -framework CoreFoundation
out/probe
```

Within the first few seconds, click **Test** on the paired sender. Alternatively, quit only the sending app and invoke the same test from its built executable.

```sh
"out/Mac Mic Relay.app/Contents/MacOS/MicRelay" --test-tone
```

The receiving probe exits after eight seconds. A clean two-second 1 kHz signal produces approximately 2,000 positive crossings and ends in silence. The sender reports network round-trip time and receiver feedback. A passing sender check alone cannot prove the driver produced samples.

## Observed run on December 15, 2026

On an Apple silicon MacBook Air running macOS 27.0 and a Mac mini running macOS 27.0.1 connected directly through Tailscale, the installed sender's test command and the installed receiver passed. The virtual device registered as a mono 48 kHz input. The receiving app reported an active reader. The peer handshake showed 4 ms round trip in this sample. The probe observed 385,024 frames, 75,973 samples above threshold, 2,000 positive crossings and 223,519 trailing quiet frames. The receiver reported zero recovered and zero concealed packets during that run. Do not extrapolate this result to a relayed or distant path.

Local Swift tests (18), the C harness, production build, signature verification and workflow lint passed. No physical microphone was opened by these tests. Speech quality, first-use consent, key delivery in full-screen Parsec, sustained CPU use and perceived end-to-end delay remain manual checks.

## Manual acceptance

1. Select the virtual mic in a recorder on the receiver. Grant microphone access only in the app you intend to use. Check that the level responds to your voice and that stopping the sender leads to silence.
2. Test a short hold in windowed and full-screen remote desktop. Check that **LIVE** disappears immediately on release. Use the menu bar switch if the client intercepts the keys.
3. Pause the receiver or quit it while sending. Confirm that the mic stops and reconnecting stays muted. Repeat with a change of default input on the sending Mac.
4. Confirm the sender stays muted across sleep and wake. Check for returned voice or audio dropouts over a full call before relying on this for meetings.
