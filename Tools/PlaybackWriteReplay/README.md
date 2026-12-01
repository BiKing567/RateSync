Run from the repository root on macOS:

```sh
swift Tools/PlaybackWriteReplay/run.swift
```

The runner extracts the current production confirmation method and substitutes a virtual clock and dispatch group. Player resolution, process routes, query validity, and the DAC are fakes. Both players retain the same output PIDs. The target answers at 20 ms and the paused peer at 320 ms. In the negative case the target pauses 85 ms after its first answer without an event. The fake DAC starts at 44.1 kHz/32 bit and records format writes. This checks the write decision with simulated playback events and hardware.

An optional first argument selects a source file for mutation testing in a scratch directory.
