#!/bin/sh
set -eu

die() {
	printf '%s\n' "$*" >&2
	exit 1
}

[ "$(id -u)" -eq 0 ] || die 'Run this script as root.'
umask 077

ps
while :; do
	printf '\nPID to trace (Enter to cancel): '
	IFS= read -r pid || exit 0
	case "$pid" in
		'') exit 0 ;;
		0*|*[!0-9]*) printf 'Enter a positive PID.\n'; continue ;;
	esac
	[ -d "/proc/$pid/task" ] && break
	printf 'PID %s is no longer available.\n' "$pid"
done

while :; do
	printf '\n%s\n' '1. System calls (entry and return)' \
		'2. Kernel functions' '3. Kernel function graph (calls and durations)'
	printf 'Trace mode [1]: '
	IFS= read -r mode || exit 0
	case "$mode" in
		1|'') tracer=nop; pid_filter=set_event_pid; fork_option=event-fork ;;
		2) tracer=function; pid_filter=set_ftrace_pid; fork_option=function-fork ;;
		3) tracer=function_graph; pid_filter=set_ftrace_pid; fork_option=function-fork ;;
		*) printf 'Invalid trace mode.\n'; continue ;;
	esac
	break
done

printf 'Follow new threads and child processes? [y/N]: '
IFS= read -r follow || exit 0

trace_root=/sys/kernel/tracing
if [ ! -d "$trace_root/instances" ]; then
	mount -t tracefs tracefs "$trace_root" || die 'Could not mount tracefs.'
fi

instance=$trace_root/instances/gaspard-$$
mkdir "$instance" || die 'Could not create an isolated trace instance.'
cleanup() {
	if rmdir "$instance"; then
		trap - EXIT
	else
		printf 'Could not remove trace instance %s.\n' "$instance" >&2
	fi
}
trap cleanup EXIT
trap 'exit 1' HUP TERM
trap 'exit 130' INT

printf '0\n' > "$instance/tracing_on"
# The ring buffer size is per CPU.
printf '128\n' > "$instance/buffer_size_kb"

set --
for task in "/proc/$pid/task/"*; do
	[ -d "$task" ] || continue
	set -- "$@" "${task##*/}"
done
[ "$#" -gt 0 ] || die "PID $pid exited before tracing started."
[ -w "$instance/$pid_filter" ] || die 'PID filtering is unavailable for this tracer.'
printf '%s\n' "$*" > "$instance/$pid_filter"
case "$follow" in
	y|Y|yes|YES) printf '1\n' > "$instance/options/$fork_option" ;;
esac

if [ "$tracer" = nop ]; then
	[ -w "$instance/events/syscalls/enable" ] || die 'System call events are unavailable.'
	printf '1\n' > "$instance/events/syscalls/enable"
else
	if ! printf '%s\n' "$tracer" > "$instance/current_tracer"; then
		die "The $tracer tracer is unavailable."
	fi
fi

printf '1\n' > "$instance/tracing_on"
printf '\nTracing PID %s. Press Enter to stop and save.\n' "$pid"
IFS= read -r stop || :
printf '0\n' > "$instance/tracing_on"

output=$(mktemp "/tmp/gaspard-trace-$pid.XXXXXX")
if ! cat "$instance/trace" > "$output"; then
	rm -f "$output"
	die 'Could not save the trace.'
fi
cleanup
printf 'Trace saved to %s\n' "$output"
sed -n '/^# entries-in-buffer\/entries-written:/p' "$output"
printf 'View the trace now? [y/N]: '
IFS= read -r view || exit 0
case "$view" in
	y|Y|yes|YES) more "$output" ;;
esac
