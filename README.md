# Mac Mic Relay

Use a MacBook's microphone in apps on another Mac over Tailscale. Keep using Parsec or Apple Screen Sharing for the desktop. The receiver provides a mono, input-only Core Audio device. The sender starts muted and stays muted after a lost connection.

**Personal preview · macOS 14+ · two Macs · Tailscale IPv4.** The first build was tested on Apple silicon with macOS 27. The two-second tone test works without microphone permission. Real-world speech quality, shortcut availability in full-screen remote sessions and performance over the internet need separate testing.

<img src="docs/panel.png" width="360" alt="Sender panel during a simulated signal test">

*Panel rendered with example statistics. [Validation notes](docs/validation.md) list measured results.*

## Quickstart

Use two trusted Macs signed in to a Tailscale network that permits UDP 49385 between the two peers. Build with a current Xcode and macOS SDK. Only the receiving Mac needs an administrator for the driver. Review the [driver notes](Driver/README.md) before installing.

```sh
bash scripts/build.sh
```

1. Copy **out/Mac Mic Relay.app** to Applications on each Mac. The app is built for the build machine's processor by default. For mixed architectures build locally on each Mac. Use builds you trust. Local builds are ad-hoc signed and have no Apple notarization.
2. On the **receiving Mac**, close audio work first. Run `bash scripts/install-driver.sh out/MicRelay.driver` from this checkout. This briefly restarts Core Audio and may change your default input. Check System Settings → Sound → Input.
3. Open **Mac Mic Relay** on both Macs. Choose **Receive** on the desktop and **Send** on the laptop. Enter the other Mac's Tailscale IPv4 address on each. Generate a key on **one** Mac and transfer it privately to the other. Save both with the same key. Keep the key out of screenshots, chat, issues and shell history.
4. Select **Mac Mic Relay** as the microphone in your receiving app. Before a call, click **Test** on the sender. The tone goes to the virtual input, so an app with that mic selected can record or transmit it. Check the receiving app's level meter. “Signal confirmed” means the receiving app processed frames. “Input in use” means a Core Audio client has the device open.
5. Click **Turn mic on** on the sending Mac and allow macOS microphone access. Click **Stop** when done. Use the menu bar icon to hide or reopen the panel. Hiding the panel keeps an active mic live. Quit stops it.

## Everyday controls

- **Hold Control–Option–M** to talk. Releasing stops capture. The hold has a 60-second limit in case a remote desktop app intercepts release. A remote app may capture the entire shortcut. The mic button stays available.
- **Right-click the sender's menu bar icon** to toggle hands-free transmission. Look for **LIVE**. Toggle it off when finished.
- **Pause receiving** on the other Mac to stop its stream. Resuming the receiver does not turn on the sender's mic. Re-enable capture explicitly after a disconnect, sleep or microphone change.
- **Round trip** measures network heartbeat time. **Buffer** covers the receiver's software queue only. **Recovered** counts packets reconstructed from redundant frames. **Lost** counts concealed gaps. These counters cover one stream and do not measure end-to-end delay.

## How audio travels

Swift captures the default input with AVAudioEngine. Each authenticated datagram carries 10 ms of 24 kHz mono Int16 PCM plus the previous frame for recovery. The receiving app reorders packets, smooths small losses, compensates for clock drift and interpolates to 48 kHz Float32. The HAL plug-in supplies those samples to Core Audio clients without playing them on the speakers.

This format trades bandwidth for simplicity. Steady speech uses roughly 0.82 Mbit/s of UDP payload before network overhead. The software and driver each target about 30 ms of prebuffering. There is no relay service, cloud recording, conversational AI, automatic noise suppression or return-audio channel in this app.

### Privacy and trust

The app binds to your paired Tailscale IPv4 address and connects only to the other configured endpoint. CryptoKit ChaChaPoly authenticates packets with a random 256-bit pairing key. A fresh receiver challenge, session identity, control sequence and stream generation reject stale sessions and delayed frames from earlier mutes. The key lives in a user-only configuration file in `~/Library/Application Support/com.ichen27.MicRelay/`. This is local file protection, not Keychain storage. Copying a key can expose it to clipboard history or Universal Clipboard. Generate a new key on one Mac and replace both copies to revoke it.

The [local driver handoff](Driver/README.md#local-transport-and-timing) uses unencrypted loopback UDP 49386. It trusts other processes on the receiving Mac. Use a trusted single-user machine. The app cannot identify which client is reading audio. Buffered sound may drain briefly after mute. No independent security audit has been performed.

## Troubleshooting and removal

- **Finding peer** — verify both addresses and roles, the shared key, Tailscale connectivity, macOS network permission and the firewall prompt for this app. Quit duplicate copies using the same port.
- **Input missing** — verify installation on the receiver with `system_profiler SPAudioDataType`. Reopen apps that cache their microphone list. The driver is installed separately from the menu bar app.
- **Silent audio** — confirm the receiving app selected the virtual mic and has mic permission. Check the sender's default input and permission under System Settings → Privacy & Security → Microphone. A test tone confirms networking without testing physical capture.
- **Remove** — quit both copies, switch apps to another input, run `bash scripts/uninstall-driver.sh` on the receiving Mac and remove both app copies. Remove the pairing directory on each Mac to forget the key.

## Development

```sh
bash ci/run.sh
```

This runs Swift tests, exercises the C driver with synthetic samples and a loopback socket, then builds and verifies the app and driver. No installation, network peer or microphone permission is needed for CI. See [artifacts](docs/artifacts.md), [integration testing](docs/validation.md) and [project conventions](AGENTS.md).

Contributions should include a focused test or a reproducible two-Mac check. Report problems with macOS versions, direction, observed status and reproduction steps. Omit private IPs, pairing keys and recordings.

## License

[MIT](LICENSE). The virtual device adapts parts of [Telemic v0.8.1](https://github.com/peakviber/telemic/tree/v0.8.1/macos/Driver) under its [original MIT notice](Driver/LICENSE-Telemic.txt), included with the app and driver.
