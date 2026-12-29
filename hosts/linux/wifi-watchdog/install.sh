#!/usr/bin/env bash
# Installs or updates wifi-watchdog on this machine. Run with sudo.
set -euo pipefail
cd "$(dirname "$0")"

install -m 755 wifi-watchdog.sh /usr/local/sbin/wifi-watchdog
install -m 644 wifi-watchdog.service /etc/systemd/system/wifi-watchdog.service
systemctl daemon-reload
systemctl enable wifi-watchdog.service
systemctl restart wifi-watchdog.service
systemctl --no-pager status wifi-watchdog.service
