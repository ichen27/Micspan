# MicRelay virtual input

This macOS Core Audio plug-in publishes one 48 kHz mono floating-point input with UID `com.ichen27.MicRelay.input`. Apps can select it as a microphone. It has no playback stream. The receiving app handles peer approval and network audio outside the audio service.

## Build and verify

Run from the repository root on a Mac with the Xcode Command Line Tools.

```sh
bash Driver/test.sh
bash scripts/build-driver.sh out
codesign --verify --strict out/MicRelay.driver
```

The test sends generated audio through an ephemeral localhost socket and the driver's input callback. It also exercises clock skew, queue limits, successive readers, invalid packets, stalled audio and format negotiation. It requires no microphone permission. These checks leave the system driver directory untouched.

## Receiver installation

Close calls and audio work before installing or removing the driver. Both operations require administrator privileges and restart Core Audio system-wide for a few seconds. macOS may change the default input when a new device appears. Check Sound settings afterward.

```sh
bash scripts/install-driver.sh out/MicRelay.driver
```

The installation target is `/Library/Audio/Plug-Ins/HAL/MicRelay.driver`. An ad-hoc signature checks integrity only. Install only a build from a trusted source. To remove the device, switch any apps using it to another input and run the following from the repository root.

```sh
bash scripts/uninstall-driver.sh
```

## Local transport and timing

The driver accepts a 1,924-byte UDP datagram on `127.0.0.1:49386` every 10 ms. Four ASCII bytes `MRL1` precede 480 little-endian Float32 samples. The driver bounds samples to ±1, replaces non-finite values with silence, and discards packets of any other length or magic. Only a local process can feed this socket. **The local transport does not authenticate individual processes.** Use on a trusted receiver. Another local process could inject audio, or bind the port first and receive the local stream. A device visible in Sound settings alone does not confirm successful delivery.

The receiver thread ignores packets while no app has the input open. On the first read session, the device starts with a fresh queue. Normal callbacks use a 30 ms prebuffer, a gentle ±0.1% correction outside the 15–45 ms range, and a catch-up above 70 ms. Packets older than 100 ms are discarded even across sleep. These are local buffer settings, not measured network latency. Missing samples become silence. Existing buffered audio can drain briefly after the sender stops.

## Source and licensing

The HAL interface and plug-in metadata derive from [Telemic v0.8.1](https://github.com/peakviber/telemic/tree/v0.8.1/macos/Driver) by Ning Kuang under the [MIT license](LICENSE-Telemic.txt). This adaptation uses distinct device, factory and bundle identifiers and a different local wire format, queue, timing and restart handling. The original license is included in the compiled bundle.
