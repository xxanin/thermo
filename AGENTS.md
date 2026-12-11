# thermo

Fan control daemon (`thermod`) for Apple Silicon MacBooks. Swift + a small C target for AppleSMC access, SwiftPM,
no dependencies, builds with the Command Line Tools alone (no Xcode).

## Project

- `Sources/SMC`: AppleSMC calls via IOKit. C because the SMC call takes an exact 80-byte struct.
- `Sources/thermod`: sensors and fans (`Hardware.swift`), the rules file (`Rules.swift`), the daemon and CLI
  (`main.swift`).
- Runs as the LaunchDaemon `local.thermod` (root, `/usr/local/bin/thermod run <rules>`), installed by
  `install.sh`. The CLI reads the SMC without root; only `run` and `release` need it.
- Safety first: the fans go back to macOS (`F<n>Md` = 0) below every rule, on sleep, on any exit signal, at
  startup, and when no CPU sensor reads. Never leave a fan forced.
- Sensor keys are mapped for M2 Pro. Power-gated core keys read junk, so `TVV0` stands in; other Tp/Te keys are
  idle-spiking hotspots and stay out.

## Checking changes

```sh
swift build -c release
.build/release/thermod status [rules]   # read-only; compare before/after with numbers masked
.build/release/thermod keys T           # every temperature key
scripts/heat.sh [secs]                  # staged CPU load to walk the rules (with scripts/test-rules)
```

Running `run` or `install.sh` takes over the real fans; ask first.

## Code style

- **Avoid comments; write code that does not need them.** A comment is allowed only where the logic is very hard
  to follow otherwise (SMC quirks, safety ordering), and then it says why in one or two short lines. No
  restating comments, file headers, `// MARK:` dividers, commented-out code or TODOs.
- **Clear over clever.** No nested ternaries, no assignments inside expressions, no tuples read by position, no
  inline magic numbers, no cryptic short names outside tiny loops or closures.
- **No bloat.** No generic helpers, wrappers, options or "for later" code.
- **Refactors keep behaviour identical.** If a cleanup would change what the fans do, flag it instead.

## Git

- One short line, conventional prefix, lower case, imperative: `feat: ...`, `fix: ...`, `refactor: ...`,
  `docs: ...`, `chore: ...`. No body, no `Co-Authored-By` or other trailers.
- Commit only when asked. Never commit `.build/`.
