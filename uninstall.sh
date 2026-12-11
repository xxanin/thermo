#!/bin/bash
# Remove thermod and give the fans back to macOS. Usage: sudo ./uninstall.sh
set -uo pipefail
label=local.thermod
bin=/usr/local/bin/thermod

[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }

# bootout sends SIGTERM, which releases the fans; release again in case it was stuck.
launchctl bootout system/$label 2>/dev/null
[ -x "$bin" ] && "$bin" release
rm -f "/Library/LaunchDaemons/$label.plist" "$bin" /var/log/thermod.log* /etc/newsyslog.d/thermod.conf
echo "thermod removed; your rules file in ~/.config/thermo was left alone"
