#!/bin/sh
set -eu
export LC_ALL=C

die() { printf '%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die 'Run this script as root.'

printf 'New account name (Enter to cancel): '
IFS= read -r login || exit 1
case "$login" in
	'') exit 0 ;;
	[!a-z_]*|*[!a-z0-9_-]*) die 'Use lowercase letters, digits, hyphens or underscores. Start with a letter or underscore.' ;;
esac
[ "${#login}" -le 32 ] || die 'The account name must be at most 32 characters long.'
if id "$login" >/dev/null 2>&1; then
	die "Account $login already exists."
fi

home=/home/$login
[ ! -e "$home" ] && [ ! -L "$home" ] || die "Directory $home already exists."
[ -t 0 ] || die 'A terminal is required to enter the password.'
mkdir -p /home
adduser -D -h "$home" -s /bin/sh "$login"

printf 'Choose a password for %s.\n' "$login"
if ! passwd -a sha512 "$login"; then
	die "Account created and locked. Run passwd -a sha512 $login to set its password."
fi
printf 'Account %s created. Home directory: %s\n' "$login" "$home"
