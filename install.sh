#!/bin/bash
# Install thermod as a LaunchDaemon. Usage: sudo ./install.sh
set -euo pipefail
label=local.thermod
bin=/usr/local/bin/thermod
plist=/Library/LaunchDaemons/$label.plist
logf=/var/log/thermod.log
rot=/etc/newsyslog.d/thermod.conf
src=$(cd "$(dirname "$0")" && pwd)

[ "$(id -u)" -eq 0 ] || { echo "run with sudo"; exit 1; }
user=${SUDO_USER:?run via sudo from your user account}
rules=$(eval echo "~$user")/.config/thermo/rules
if [ ! -f "$rules" ]; then
    sudo -u "$user" mkdir -p "$(dirname "$rules")"
    sudo -u "$user" cp "$src/rules.example" "$rules"
    echo "created $rules from rules.example"
fi

launchctl bootout system/$label 2>/dev/null || true
if pgrep -xq thermod; then echo "another thermod is running (pid $(pgrep -x thermod | xargs)); stop it first"; exit 1; fi

sudo -u "$user" -H swift build -c release --package-path "$src"
install -d -o root -g wheel -m 755 /usr/local/bin
install -o root -g wheel -m 755 "$src/.build/release/thermod" "$bin"

cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key>
    <array><string>$bin</string><string>run</string><string>$rules</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>StandardOutPath</key><string>$logf</string>
    <key>StandardErrorPath</key><string>$logf</string>
</dict>
</plist>
PLIST
chown root:wheel "$plist"
chmod 644 "$plist"

echo "$logf root:wheel 644 3 512 * J" > "$rot"
chmod 644 "$rot"

launchctl bootstrap system "$plist"
sleep 3
launchctl print system/$label | grep -E "^\s+state" || true
tail -n 5 "$logf"
echo "installed: $bin, rules $rules, log $logf"
echo "use: thermod [status] | auto | max | system | restart | log"
