#!/usr/bin/env bash
# Gets a Linux machine back online when its Wi-Fi card gets stuck. See README.md.
#
#   wifi-watchdog         watch the connection (what the systemd service runs)
#   wifi-watchdog reset   reset the Wi-Fi card once, to test that it reconnects
set -u

CHECK_EVERY=15   # seconds between checks
RESET_AFTER=120  # offline this long: reset the card. Normal reconnects take seconds.
RESET_EVERY=180  # still offline: reset again this often
REBOOT_AFTER=600 # offline this long: reboot
MIN_UPTIME=3600  # never reboot sooner than this after a boot, so an access point outage can't
                 # cause a reboot loop

iface="" device="" driver=""

log() { echo "$*"; }

# Any default route counts, so this does nothing while Ethernet is connected. networkd drops the
# route as soon as Wi-Fi disconnects. If `ip` itself fails, assume online rather than reboot.
online() {
  local routes
  routes=$(ip -4 route show default) || return 0
  [[ -n $routes ]]
}

uptime_seconds() { cut -d. -f1 /proc/uptime; }

# Remembers the card while its interface exists, since the interface disappears during a reset.
find_wifi() {
  local path
  for path in /sys/class/net/wl*; do
    [[ -e $path/device/driver ]] || continue
    iface=${path##*/}
    device=$(basename "$(readlink -f "$path/device")")
    driver=$(readlink -f "$path/device/driver")
    return 0
  done
  return 1
}

# Detaches the card from its driver and attaches it again, which starts the card from scratch.
reset_wifi() {
  if [[ -z $device ]]; then
    log "no Wi-Fi card found to reset"
    return 1
  fi
  log "resetting $iface ($device, ${driver##*/})"
  echo "$device" > "$driver/unbind"
  sleep 3
  echo "$device" > "$driver/bind"
  local _
  for _ in {1..20}; do
    [[ -e /sys/class/net/$iface ]] && break
    sleep 1
  done
  systemctl restart "netplan-wpa-$iface.service"
}

watch() {
  local offline_since="" next_reset=0 reset_pid="" offline reboot_blocked=""
  while true; do
    find_wifi
    if online; then
      [[ -n $offline_since ]] && log "back online after $((SECONDS - offline_since))s"
      offline_since="" reboot_blocked=""
    elif [[ -z $offline_since ]]; then
      log "offline"
      offline_since=$SECONDS
      next_reset=$RESET_AFTER
    else
      offline=$((SECONDS - offline_since))
      if ((offline >= REBOOT_AFTER)) && (($(uptime_seconds) >= MIN_UPTIME)); then
        log "offline for ${offline}s, rebooting"
        systemctl reboot
        sleep 300
      elif ((offline >= next_reset)); then
        if ((offline >= REBOOT_AFTER)) && [[ -z $reboot_blocked ]]; then
          log "not rebooting: booted less than ${MIN_UPTIME}s ago"
          reboot_blocked=1
        fi
        # In the background, so a reset that hangs in the driver can't stop the reboot.
        if [[ -z $reset_pid ]] || ! kill -0 "$reset_pid" 2> /dev/null; then
          reset_wifi &
          reset_pid=$!
        fi
        next_reset=$((offline + RESET_EVERY))
      fi
    fi
    sleep "$CHECK_EVERY"
  done
}

main() {
  case ${1:-watch} in
    watch) watch ;;
    reset) find_wifi; reset_wifi ;;
    *) echo "usage: wifi-watchdog [reset]" >&2; exit 2 ;;
  esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
