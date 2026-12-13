#!/usr/bin/env bash
# Regression checks that do not need root, an Arch host or a QEMU disk.
set -euo pipefail

scripts=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

(
    source "$scripts/../pkg/luna-installer/luna-install"
    LOG="$scratch/install.log"
    FAILMARK="$scratch/install.failed"
    PCI_DEVICES="$scratch/pci"

    mkdir -p "$PCI_DEVICES/card"
    printf '0x030000\n' > "$PCI_DEVICES/card/class"
    printf '0x10de\n' > "$PCI_DEVICES/card/vendor"
    printf '0x1c03\n' > "$PCI_DEVICES/card/device"
    has_nvidia
    if has_modern_nvidia; then
        echo 'A Pascal GPU was offered the open NVIDIA driver.' >&2
        exit 1
    fi
    printf '0x1f08\n' > "$PCI_DEVICES/card/device"
    has_modern_nvidia

    is_uefi() { return 0; }
    ask() { return 1; }
    lsblk() {
        printf '%s\n' '/dev/test1 1G part 0 c12a7328-f81f-11d2-ba4b-00a0c93ec93b vfat' \
            '/dev/test2 30G part 0 0fc63daf-8483-4772-8e79-3d69d8477de4 ext4'
    }
    d() {
        case $2 in
            'Root partition')
                [[ " $* " != *' /dev/test1 '* ]] || return 1
                printf '/dev/test2\n' ;;
            'EFI partition') printf '/dev/test1\n' ;;
        esac
    }
    run() { printf '%s\n' "$*" >> "$LOG"; }
    CFG[disk]=/dev/test
    screen_manual_partitions
    [[ ${CFG[espformat]} == no ]]
    do_format
    if grep -Fq 'mkfs.fat' "$LOG"; then
        echo 'The installer attempted to format an existing ESP.' >&2
        exit 1
    fi

    dialog() {
        local line
        while IFS= read -r line; do :; done
        return "$dialog_status"
    }
    dialog_status=0
    install_all() { false; echo 'worker continued after failure' >> "$LOG"; }
    install_with_gauge
    [[ -s $FAILMARK ]]
    if grep -Fq 'worker continued after failure' "$LOG"; then
        echo 'Errexit was disabled inside the installer worker.' >&2
        exit 1
    fi

    rm "$FAILMARK"
    install_all() { :; }
    install_with_gauge
    [[ ! -e $FAILMARK ]]
    dialog_status=1
    install_with_gauge
    [[ $(< "$FAILMARK") == *'progress window: 1'* ]]

    target="$scratch/target"
    mkdir -p "$target/etc/pacman.d/gnupg"
    swapon() { :; }
    mountpoint() { [[ $1 == -q && $2 == "$target" ]]; }
    gpgconf() {
        [[ $* == "--homedir $target/etc/pacman.d/gnupg --kill all" ]] || return 1
        agent_stopped=yes
    }
    umount() { [[ $1 == -R && $2 == "$target" && $agent_stopped == yes ]]; }
    agent_stopped=no
    cleanup_target "$target"
)

repo="$scratch/repo"
desc="$scratch/db/example-1-1/desc"
mkdir -p "$repo" "${desc%/*}"
archive=example-1-1-any.pkg.tar.zst
printf 'original package\n' > "$repo/$archive"
printf 'test-only signature\n' > "$repo/$archive.sig"
sum=$(sha256sum < "$repo/$archive")
sig=$(base64 < "$repo/$archive.sig" | tr -d '\r\n')
printf '%%FILENAME%%\n%s\n\n%%SHA256SUM%%\n%s\n\n%%PGPSIG%%\n%s\n' "$archive" "${sum%% *}" "$sig" > "$desc"
tar -czf "$repo/luna.db.tar.gz" -C "$scratch/db" example-1-1
cp "$repo/luna.db.tar.gz" "$repo/luna.files.tar.gz"
LUNA_REPO_SRC="$repo" bash "$scripts/publish-repo.sh" --dry-run >/dev/null

# The old count-based validation accepted these two inconsistent repositories.
mv "$repo/$archive" "$repo/example-2-1-any.pkg.tar.zst"
mv "$repo/$archive.sig" "$repo/example-2-1-any.pkg.tar.zst.sig"
if bash "$scripts/check-repo.sh" "$repo" > "$scratch/repo.log" 2>&1; then
    echo 'The verifier accepted a database pointing to a missing package.' >&2
    exit 1
fi
grep -Fq 'missing archive or signature' "$scratch/repo.log"
mv "$repo/example-2-1-any.pkg.tar.zst" "$repo/$archive"
mv "$repo/example-2-1-any.pkg.tar.zst.sig" "$repo/$archive.sig"
printf 'altered package\n' > "$repo/$archive"
if bash "$scripts/check-repo.sh" "$repo" > "$scratch/repo.log" 2>&1; then
    echo 'The verifier accepted a package with an incorrect checksum.' >&2
    exit 1
fi
grep -Fq 'checksum mismatch' "$scratch/repo.log"
printf 'original package\n' > "$repo/$archive"
printf 'different signature\n' > "$repo/$archive.sig"
if bash "$scripts/check-repo.sh" "$repo" > "$scratch/repo.log" 2>&1; then
    echo 'The verifier accepted a detached signature that differed from the database.' >&2
    exit 1
fi
grep -Fq 'signature mismatch' "$scratch/repo.log"
echo 'Stable update regression checks passed.'
