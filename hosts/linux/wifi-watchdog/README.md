# wifi-watchdog

Gets sol back online when its Wi-Fi card gets stuck.

sol's card (a Realtek RTL8821CE) sometimes fails when an access point changes channel. The kernel
logs `failed to finalize channel switch, disconnecting`, and every attempt to reconnect can then
time out. sol keeps running but looks dead from outside, and every app goes down with it, because
all ingress goes through sol. This happened on 2026-12-23 and 2026-12-29 (UTC), and a reboot fixed
it both times. Ethernet would avoid the problem.

A systemd service checks for a default route every 15 seconds:

| Offline for | Action                                                                   |
| ----------- | ------------------------------------------------------------------------ |
| 2 minutes   | Reset the card (detach and reattach its driver), then every 3 minutes    |
| 10 minutes  | Reboot, unless the machine booted less than an hour ago                  |

It works with any PCI Wi-Fi card on a machine that uses netplan and systemd-networkd. luna's Intel
AX210 hasn't had this problem.

## Install or update

ArgoCD doesn't manage this. From this repo's root:

```sh
scp -r hosts/linux/wifi-watchdog sol: && ssh -t sol 'sudo ./wifi-watchdog/install.sh'
```

## Test the reset

This takes the machine offline for a few seconds. Do it once the machine has been up for an hour, so
the reboot can step in if the card doesn't come back:

```sh
ssh -t sol 'sudo systemd-run --collect --unit=wifi-reset-test /usr/local/sbin/wifi-watchdog reset'
```

## Logs

```sh
ssh sol 'journalctl -u wifi-watchdog -u wifi-reset-test --no-pager -n 50'
```
