#!/usr/bin/env bash
set -euo pipefail

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

case ${1-} in
    -h|--help)
        cat <<'HELP'
Usage: ./build-toolchain.sh

Build or reuse the Buildroot GCC and Binutils toolchains for Linux x86,
x86-64, or both. Package the selected SDKs, their libc and Linux UAPI
headers, and the GaspardLinux installer in one ZIP archive.

The current Buildroot output is preferred for its configured architecture.
A missing architecture can be built in a separate output directory using
the repository's config-x86 or config-x64.
HELP
        exit 0 ;;
    '') ;;
    *) fail "Unknown argument: $1. See --help." ;;
esac
[[ $# -eq 0 ]] || fail 'See --help for usage.'

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_dir=$(cd -- "$script_dir/.." && pwd -P)
package_output=$script_dir/output
[[ $(uname -s) == Linux ]] || fail 'A Linux build host is required.'
for tool in make nproc tar gzip zip unzip realpath; do
    command -v "$tool" >/dev/null || fail "Required command not found: $tool"
done

printf '%s\n' 'Buildroot GNU toolchain for Linux' \
    '  1) x86 (32-bit)' \
    '  2) x86-64 (64-bit)' \
    '  3) Both targets in one ZIP' \
    '  q) Quit'
while true; do
    read -r -p 'Choose a target [3]: ' choice || exit 0
    case ${choice:-3} in
        1) targets=(x86); selection=x86; break ;;
        2) targets=(x64); selection=x86-64; break ;;
        3) targets=(x86 x64); selection=x86-and-x86-64; break ;;
        q|Q) exit 0 ;;
        *) printf 'Enter 1, 2, 3, or q.\n' >&2 ;;
    esac
done

default_jobs=$(nproc)
while true; do
    read -r -p "Parallel build jobs [$default_jobs]: " jobs || exit 0
    jobs=${jobs:-$default_jobs}
    [[ $jobs =~ ^[1-9][0-9]*$ ]] && break
    printf 'Enter a positive whole number.\n' >&2
done

mkdir -p -- "$package_output"
work_dir=$(mktemp -d "$package_output/package.XXXXXXXX")
trap 'printf "\nBuild failed. Work directory and logs: %s\n" "$work_dir" >&2' ERR
host_arch=$(uname -m)
bundle=gaspard-linux-toolchain-$selection-host-$host_arch
bundle_dir=$work_dir/$bundle
mkdir -p -- "$bundle_dir/sdk" "$work_dir/sources"
printf '%s\n' "$host_arch" > "$bundle_dir/host-architecture"
cp -- "$script_dir/install-toolchain.sh" "$bundle_dir/install-toolchain.sh"

prepare_target() (
    local target=$1 arch_pattern='i[3-6]86' output config default_output
    local configured_arch build_vars tuple host_dir compiler sysroot existing
    local -a make_args
    if [[ $target == x64 ]]; then
        arch_pattern=x86_64
    fi

    default_output=$package_output/buildroot-$target
    if [[ -f $repo_dir/.config ]] &&
        [[ $(sed -n 's/^BR2_ARCH="\(.*\)"$/\1/p' "$repo_dir/.config") == $arch_pattern ]]; then
        default_output=$repo_dir/output
    fi
    read -r -p "Buildroot output for $target [$default_output]: " output || exit 1
    output=$(realpath -m -- "${output:-$default_output}")
    [[ $output =~ ^/[a-zA-Z0-9._/-]+$ ]] || fail "Unsupported Buildroot output path: $output"

    config=$output/.config
    if [[ $output == "$repo_dir/output" ]]; then
        config=$repo_dir/.config
    fi
    make_args=(-C "$repo_dir" "O=$output" "BR2_CONFIG=$config")
    if [[ ! -f $config ]]; then
        [[ $output != "$repo_dir/output" ]] || fail "Missing current Buildroot configuration: $config"
        [[ -f $repo_dir/config-$target ]] || fail "Missing $repo_dir/config-$target"
        mkdir -p -- "$output"
        cp -- "$repo_dir/config-$target" "$config"
        make "${make_args[@]}" olddefconfig
    fi

    configured_arch=$(sed -n 's/^BR2_ARCH="\(.*\)"$/\1/p' "$config")
    [[ $configured_arch == $arch_pattern ]] ||
        fail "$config is configured for '$configured_arch', expected Linux $target."
    build_vars=$(make -s "${make_args[@]}" printvars 'VARS=GNU_TARGET_NAME HOST_DIR')
    tuple=$(sed -n 's/^GNU_TARGET_NAME=//p' <<< "$build_vars")
    host_dir=$(sed -n 's/^HOST_DIR=//p' <<< "$build_vars")
    [[ $tuple == "$configured_arch-"*linux* && $host_dir == /* ]] ||
        fail "Cannot determine the Linux toolchain paths from $config."
    for existing in "$host_dir"/bin/*-linux-*-gcc; do
        [[ ! -x $existing || $existing == "$host_dir/bin/$tuple-gcc" ]] ||
            fail "$output contains another Linux toolchain. Use a separate output directory."
    done

    compiler=$host_dir/bin/$tuple-gcc
    if [[ -x $compiler ]]; then
        sysroot=$("$compiler" -print-sysroot)
    else
        sysroot=
    fi
    if [[ -z $sysroot || ! -x $host_dir/bin/$tuple-g++ || ! -f $sysroot/usr/include/linux/version.h ||
          ! -f $sysroot/usr/include/stdio.h || ! -f $sysroot/usr/lib/libc.so ]]; then
        printf 'Building the Linux toolchain for %s (log: %s)\n' "$tuple" "$work_dir/$target-build.log"
        make "${make_args[@]}" -j "$jobs" toolchain > "$work_dir/$target-build.log" 2>&1
    fi
    sysroot=$("$compiler" -print-sysroot)
    [[ $sysroot == "$host_dir/"* &&
       -f $sysroot/usr/include/linux/version.h && -f $sysroot/usr/include/stdio.h ]] ||
        fail "Missing Buildroot libc or Linux headers for $tuple in $output."

    printf 'Preparing the relocatable Buildroot SDK for %s\n' "$tuple"
    make "${make_args[@]}" -j "$jobs" host-patchelf > "$work_dir/$target-sdk.log" 2>&1
    # Export an already built toolchain without building the target image.
    make "${make_args[@]}" -o world PACKAGES= host-finalize prepare-sdk >> "$work_dir/$target-sdk.log" 2>&1

    printf 'Packaging %s\n' "$tuple"
    tar --owner=0 --group=0 --numeric-owner -C "$host_dir" -cf - . |
        gzip -1 > "$bundle_dir/sdk/$tuple.tar.gz"

    printf 'Collecting toolchain sources and licenses for %s\n' "$tuple"
    make "${make_args[@]}" 'PACKAGES=toolchain host-patchelf' \
        "LEGAL_INFO_DIR=$work_dir/sources/$tuple" legal-info > "$work_dir/$target-sources.log" 2>&1
)

for target in "${targets[@]}"; do
    prepare_target "$target"
done

# Keep the release sources and patches without exposing the local system configuration.
tar -C "$work_dir" --exclude=buildroot.config --exclude=legal-info.sha256 -cf - sources |
    gzip -1 > "$bundle_dir/sources.tar.gz"

cat > "$bundle_dir/README.txt" <<README
GaspardLinux GNU Toolchains

Host architecture: $host_arch
Each SDK contains Buildroot's target GCC, GNU Binutils, C library, C++
runtime and Linux userspace API headers. The headers are in the target
sysroot under usr/include/linux, usr/include/asm and usr/include/asm-generic.
The sources.tar.gz archive contains the toolchain sources, patches, licenses
and manifests collected by Buildroot.

On GaspardLinux, extract this ZIP and run:

    bash install-toolchain.sh

The default destination is ~/.local/opt/gaspard-toolchain. You can pass
an absolute destination path as the first argument. The installer will
relocate and verify every SDK in the ZIP.

Add <destination>/<target-tuple>/bin to PATH or call <target-tuple>-gcc
and <target-tuple>-g++ by their full paths.
README

bash "$bundle_dir/install-toolchain.sh" "$work_dir/check-install"
archive=$package_output/$bundle-${work_dir##*.}.zip
printf 'Creating ZIP archive\n'
(
    cd -- "$work_dir"
    zip -qr -0 "$work_dir/toolchain.zip" "$bundle"
)
unzip -tq "$work_dir/toolchain.zip"
mv -- "$work_dir/toolchain.zip" "$archive"
rm -rf -- "$work_dir"
printf 'Archive ready: %s\n' "$archive"
