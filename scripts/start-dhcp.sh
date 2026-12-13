#!/bin/sh
# DHCP for the ST16, foreground so systemd supervises it.
set -eu

exec /usr/sbin/dnsmasq -k -C /etc/cgo3-bridge/dnsmasq.conf
