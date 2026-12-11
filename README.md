# thermo

> **Note:** thermo is vibe-coded and made for my personal use. It's tailored to
> my own use cases and tested on exactly one machine (M2 Pro MacBook Pro, macOS
> 27). Feel free to try it or borrow from it.

A tiny fan control daemon for Apple Silicon MacBooks. The fans follow a few
simple temperature rules from a text file instead of macOS's own curve, and go
back to macOS whenever no rule applies.

```
$ thermod   # example while under load
daemon   running, pid 526
mode     auto
power    adapter
rule     35% (any 79.0° > 78°)
fan 0    2750 rpm  forced, target 2750  (1350-5349)
fan 1    2970 rpm  forced, target 2970  (1458-5777)
cpu 79.0°  gpu 61.2°  battery 31.0°  ssd 33.4°  board 40.1°
```

## Install

It needs the Command Line Tools, so make sure you have them:

```sh
xcode-select --install
```

Then:

```sh
git clone https://github.com/xxanin/thermo
cd thermo
sudo ./install.sh
```

This builds `thermod`, installs it to `/usr/local/bin` and runs it as a
LaunchDaemon (it needs root to set fan speeds). If you don't have
`~/.config/thermo/rules` yet, it copies `rules.example` there. Quit any other
fan control app first, two of them will fight over the fans.

`sudo ./uninstall.sh` removes it and gives the fans back to macOS. Your rules
file is left alone.

The sensor list is mapped for M2 Pro. On other Apple Silicon Macs some sensors
may be missing (`thermod log` lists them); if no CPU sensor is found at all, it
just leaves the fans to macOS.

## Use

```sh
thermod           # status: daemon, mode, active rule, fans, temps
thermod auto      # fans follow the rules (default)
thermod max       # full speed until `thermod auto`
thermod system    # macOS controls the fans, the daemon stays idle
thermod restart   # restart the daemon
thermod log       # follow the daemon log
```

Rules live in `~/.config/thermo/rules` and are reloaded on save:

```
interval 10      # secs between rule checks
ramp 10          # secs every speed change takes
hyst 1           # °C under a rule's limit before fans step down

adapter  35  any      78     # on power: 35% when anything is above 78°
adapter 100  any      95
battery  30  battery  34     # on battery: 30% when the battery is above 34°
```

A rule is `<adapter|battery> <percent> <sensor> <above °C>`, where the sensor is
`any`, `cpu`, `gpu`, `battery`, `ssd` or `board`, and the percent is between
each fan's min and max speed. See `rules.example` for a full curve.

## How it works

- **Sensors.** Reads temperatures straight from the SMC, grouped into cpu, gpu,
  battery, ssd and board. Core sensors that are powered off read junk, so a
  nearby SoC sensor stands in for them, and hotspot sensors that spike at idle
  are ignored.
- **Rules.** Checked every `interval` seconds on the current temperatures. The
  highest matching rule wins. Fans step down only `hyst` degrees below a limit,
  so they don't flap around a threshold.
- **Smooth.** Every speed change is a linear ramp over `ramp` seconds, starting
  from where the fans are.
- **Back to macOS.** Below every rule the fans ramp to their minimum and are
  then handed back to macOS, which stops them. They are also handed back on
  sleep, on exit and in `system` mode. If it crashes, launchd restarts it and
  the first thing it does is hand the fans back.
- **No sudo for daily use.** The mode is a file in your own config folder, so
  `thermod max` or `thermod auto` work without sudo.

## License

[GPL-3.0-or-later](LICENSE)
