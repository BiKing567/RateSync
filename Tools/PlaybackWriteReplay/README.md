Run from the repository root on macOS:

```sh
swift Tools/PlaybackWriteReplay/run.swift
```

The runner compiles `Quality/PlaybackWriteConfirmationCoordinator.swift` directly alongside `Tools/PlaybackWriteReplay/fixture.swift` via `xcrun swiftc` and injects a virtual clock into `PlaybackWriteConfirmationCoordinator.Environment`. Player resolution, process routes, query validity, and the DAC are fakes. Both players retain the same output PIDs. The target answers at 20 ms and the paused peer at 320 ms. In the negative case the target pauses 85 ms after its first answer without an event. The fake DAC starts at 44.1 kHz/32 bit and records format writes. This checks the write decision across all 15 scenarios with simulated playback events and hardware.

An optional first argument overrides the `PlaybackWriteConfirmationCoordinator.swift` source path (for example, for mutation testing).
