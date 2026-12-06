#!/bin/sh
set -eu

export LC_ALL=C
config=/etc/gaspard-dhcp.interface
service=/etc/init.d/S45gaspard-dhcp
ctrl_dir=/run/gaspard-wpa

is_wifi() {
	[ -d "$1/wireless" ] || [ -e "$1/phy80211" ]
}

show_interfaces() {
	printf '\nDetected interfaces\n'
	for device in /sys/class/net/*; do
		[ -d "$device" ] || continue
		name=${device##*/}
		[ "$name" != lo ] || continue
		kind=Ethernet
		is_wifi "$device" && kind=Wi-Fi
		driver=$(readlink "$device/device/driver" 2>/dev/null) || driver=unknown
		printf '\n  %s (%s, %s, driver: %s)\n' "$name" "$kind" \
			"$(cat "$device/operstate")" "${driver##*/}"
		ip addr show dev "$name"
		if [ "$kind" = Wi-Fi ] && [ -S "$ctrl_dir/$name" ]; then
			wpa_cli -p "$ctrl_dir" -i "$name" status |
				awk -F= '/^(ssid|bssid|wpa_state)=/ { print "    " $0 }'
		fi
	done
	printf '\nDefault IPv4 routes\n'
	ip -4 route show default
	printf '\nDNS servers\n'
	if [ -r /etc/resolv.conf ]; then
		awk '$1 == "nameserver" { print "  " $2 }' /etc/resolv.conf
	fi
	printf '\n'
}

select_interface() {
	printf 'Interface name (Enter to cancel): '
	IFS= read -r interface || exit 0
	case "$interface" in
		'') return 1 ;;
		lo|*[!a-zA-Z0-9_.-]*|[-.]*) printf 'Invalid interface name.\n' >&2; return 1 ;;
	esac
	[ -d "/sys/class/net/$interface" ] || {
		printf 'Interface not found.\n' >&2
		return 1
	}
}

valid_ipv4() {
	printf '%s\n' "$1" | awk -F. '
		NF != 4 { exit 1 }
		{
			for (i = 1; i <= 4; i++)
				if ($i !~ /^(0|[1-9][0-9]*)$/ || length($i) > 3 || $i > 255)
					exit 1
		}'
}

read_static() {
	printf 'IPv4 address with prefix (example 192.168.1.20/24): '
	IFS= read -r address || return 1
	prefix=${address#*/}
	case "$prefix" in
		[0-9]|[12][0-9]|3[012]) ;;
		*) printf 'Enter an IPv4 address with a prefix from 0 to 32.\n' >&2; return 1 ;;
	esac
	valid_ipv4 "${address%/*}" || { printf 'Invalid IPv4 address.\n' >&2; return 1; }

	printf 'IPv4 gateway (Enter for none): '
	IFS= read -r gateway || return 1
	[ -z "$gateway" ] || valid_ipv4 "$gateway" || {
		printf 'Invalid gateway address.\n' >&2
		return 1
	}
	printf 'IPv4 DNS server (Enter for none): '
	IFS= read -r dns || return 1
	[ -z "$dns" ] || valid_ipv4 "$dns" || {
		printf 'Invalid DNS address.\n' >&2
		return 1
	}
}

write_wifi_config() {
	printf 'Wi-Fi network name (SSID): '
	IFS= read -r ssid || exit 1
	[ "${#ssid}" -ge 1 ] && [ "${#ssid}" -le 32 ] || {
		printf 'The SSID must be 1 to 32 bytes long.\n' >&2
		exit 1
	}
	tty_settings=$(stty -g) || exit 1
	stty -echo || exit 1
	printf 'WPA2 passphrase (Enter for an open network): '
	IFS= read -r password || exit 1
	stty "$tty_settings" || exit 1
	tty_settings=
	printf '\n'

	ssid_hex=$(printf '%s' "$ssid" | od -An -v -tx1 | tr -d '[:space:]')
	{
		printf 'network={\n\tssid=%s\n\tscan_ssid=1\n' "$ssid_hex"
		if [ -z "$password" ]; then
			printf '\tkey_mgmt=NONE\n'
		else
			# Pass the secret via stdin and keep only the derived key.
			psk=$(printf '%s\n' "$password" | wpa_passphrase "$ssid" |
				awk -F= '/^[[:space:]]*psk=[0-9a-f]+$/ && length($2) == 64 { print $2 }')
			unset password
			[ -n "$psk" ] || {
				printf 'The WPA2 passphrase must be 8 to 63 characters long.\n' >&2
				exit 1
			}
			printf '\tkey_mgmt=WPA-PSK\n\tproto=RSN\n\tpsk=%s\n' "$psk"
		fi
		printf '}\n'
	} >> "$workdir/profile"
}

cleanup() {
	if [ -n "$tty_settings" ]; then
		stty "$tty_settings"
	fi
	rm -f "$workdir/profile" "$workdir/previous"
	rmdir "$workdir"
}

lock_network() {
	[ "$(id -u)" -eq 0 ] || { printf 'Run this action as root.\n' >&2; return 1; }
	exec 9>/run/gaspard-dhcp.lock
	flock -n 9 || { printf 'Network configuration is already in progress.\n' >&2; return 1; }
}

configure() (
	select_interface || exit 1
	lock_network || exit 1
	umask 077
	workdir=$(mktemp -d /etc/.gaspard-network.XXXXXX) || exit 1
	tty_settings=
	trap cleanup EXIT
	trap 'exit 1' HUP INT TERM

	method=1
	if [ "$1" != --dhcp ]; then
		printf '1. DHCP (automatic IPv4)\n2. Static IPv4\nAddressing method (Enter to cancel): '
		IFS= read -r method || exit 1
	fi
	case "$method" in
		1) ;;
		2) read_static || exit 1 ;;
		'') exit 0 ;;
		*) printf 'Invalid addressing method.\n' >&2; exit 1 ;;
	esac

	{
		if is_wifi "/sys/class/net/$interface"; then
			printf '# wifi %s\n' "$interface"
		else
			printf '%s\n' "$interface"
		fi
		if [ "$method" = 2 ]; then
			printf '# static %s %s %s\n' "$address" "${gateway:--}" "${dns:--}"
		fi
	} > "$workdir/profile" || exit 1
	if is_wifi "/sys/class/net/$interface"; then
		write_wifi_config || exit 1
	fi

	if [ -f "$config" ]; then
		cp "$config" "$workdir/previous" || exit 1
	fi
	"$service" stop || exit 1
	if ! mv -f "$workdir/profile" "$config"; then
		"$service" start 9>&- || :
		exit 1
	fi
	if ! "$service" start 9>&-; then
		printf 'Could not start the new network configuration.\n' >&2
		"$service" stop || printf 'Could not fully stop the new connection.\n' >&2
		if [ -f "$workdir/previous" ]; then
			mv -f "$workdir/previous" "$config" || exit 1
			"$service" start 9>&- || printf 'Could not restart the previous profile.\n' >&2
		else
			rm -f "$config"
		fi
		exit 1
	fi
	if [ "$method" = 1 ]; then
		printf 'DHCP started on %s. An address will appear after a lease is obtained.\n' "$interface"
	else
		printf 'Static address %s configured on %s.\n' "$address" "$interface"
	fi
	printf 'This profile will be applied at boot.\n'
)

disconnect() (
	select_interface || exit 1
	lock_network || exit 1
	if [ -s "$config" ]; then
		IFS= read -r entry < "$config" || exit 1
		case "$entry" in
			"$interface"|"# wifi $interface")
				"$service" stop || exit 1
				rm -f "$config" || exit 1
				printf '%s disconnected and its saved profile removed.\n' "$interface"
				exit 0 ;;
		esac
	fi
	ip link set dev "$interface" down || exit 1
	printf '%s is down.\n' "$interface"
)

case "${1:-}" in
	--dhcp) show_interfaces; configure --dhcp; exit ;;
	'') ;;
	*) printf 'Usage: %s [--dhcp]\n' "$0" >&2; exit 1 ;;
esac

show_interfaces
while :; do
	printf '%s\n' '1. Show detected interfaces and current network' \
		'2. Configure Ethernet or Wi-Fi' '3. Disconnect an interface' '0. Exit'
	printf 'Choice: '
	IFS= read -r choice || exit 0
	case "$choice" in
		1) show_interfaces ;;
		2) configure interactive || : ;;
		3) disconnect || : ;;
		0|'') exit 0 ;;
		*) printf 'Invalid choice.\n' >&2 ;;
	esac
done
