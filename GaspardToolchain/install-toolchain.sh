#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

case ${1-} in
    -h|--help)
        printf '%s\n' 'Usage: bash install-toolchain.sh [absolute-install-path]' \
            'Install the extracted Linux SDKs on GaspardLinux.'
        exit 0 ;;
esac
[[ $# -le 1 ]] || fail 'See --help for usage.'
[[ $(uname -s) == Linux ]] || fail 'A Linux host is required.'
for tool in tar gzip sed readlink awk; do
    command -v "$tool" >/dev/null || fail "Required command not found: $tool"
done

bundle_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
[[ -r $bundle_dir/host-architecture ]] || fail 'Run this script from the extracted ZIP.'
host_arch=$(<"$bundle_dir/host-architecture")
[[ $(uname -m) == "$host_arch" ]] || fail "This bundle requires a Linux $host_arch host."

shopt -s nullglob
archives=("$bundle_dir"/sdk/*.tar.gz)
(( ${#archives[@]} > 0 )) || fail 'No SDK archives found. Extract the complete ZIP first.'

destination=${1:-$HOME/.local/opt/gaspard-toolchain}
[[ $destination == /* ]] || fail 'The installation path must be absolute.'
while [[ $destination == */ && $destination != / ]]; do
    destination=${destination%/}
done
[[ ! -e $destination && ! -L $destination ]] || fail "Destination already exists: $destination"
[[ $destination =~ ^/[a-zA-Z0-9._/-]+$ ]] || fail "Unsupported installation path: $destination"
parent=${destination%/*}
mkdir -p -- "${parent:-/}"
parent=$(cd -- "${parent:-/}" && pwd -P)
destination=${parent%/}/${destination##*/}
[[ $destination =~ ^/[a-zA-Z0-9._/-]+$ ]] || fail "Unsupported installation path: $destination"
mkdir -- "$destination"
trap 'rm -rf -- "$destination"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cat > "$destination/test.c" <<'C'
#include <stdio.h>
#include <linux/version.h>

int main(void)
{
    printf("%d\n", LINUX_VERSION_CODE);
    return 0;
}
C
cat > "$destination/test.cpp" <<'CPP'
#include <iostream>

int main()
{
    std::cout << "GaspardLinux SDK\n";
}
CPP

for archive in "${archives[@]}"; do
    tuple=${archive##*/}
    tuple=${tuple%.tar.gz}
    sdk=$destination/$tuple
    mkdir -- "$sdk"
    printf 'Installing %s\n' "$tuple"
    gzip -dc "$archive" | tar -xf - -C "$sdk"
    bash "$sdk/relocate-sdk.sh"

    compiler=$sdk/bin/$tuple
    sysroot=$("$compiler-gcc" -print-sysroot)
    [[ $sysroot == "$sdk/"* && -f $sysroot/usr/include/linux/version.h ]] ||
        fail "The SDK sysroot did not relocate correctly: $sysroot"
    "$compiler-gcc" "$destination/test.c" -o "$destination/test-c"
    "$compiler-g++" "$destination/test.cpp" -o "$destination/test-cxx"
    case $tuple in
        x86_64-*) elf_class=ELF64 ;;
        i[3-6]86-*) elf_class=ELF32 ;;
        *) fail "Unsupported SDK target: $tuple" ;;
    esac
    LC_ALL=C "$compiler-readelf" -h "$destination/test-c" "$destination/test-cxx" |
        awk -v expected="$elf_class" '$1 == "Class:" && $2 == expected { count++ } END { exit count != 2 }'
done

rm -- "$destination/test.c" "$destination/test.cpp" "$destination/test-c" "$destination/test-cxx"
trap - EXIT
printf 'Installed and verified SDKs in %s\n' "$destination"
