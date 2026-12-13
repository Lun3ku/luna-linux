#!/usr/bin/env bash
# Verify the package files and detached signatures against the pacman database.
set -euo pipefail
shopt -s nullglob

repo=${1:?usage: bash scripts/check-repo.sh REPO_DIR}
name=${2:-luna}
die() { printf 'Invalid Luna repository: %s\n' "$*" >&2; exit 1; }

read_manifest() {
    tar -xzOf "$1" --wildcards '*/desc' | awk '
        function emit() {
            if (file == "" || sha == "" || sig == "") exit 2
            printf "%s\t%s\t%s\n", file, sha, sig
        }
        $0 == "%FILENAME%" {
            if (file != "") emit()
            sha = sig = ""
            if (getline file <= 0) exit 2
        }
        $0 == "%SHA256SUM%" { if (getline sha <= 0) exit 2 }
        $0 == "%PGPSIG%" { if (getline sig <= 0) exit 2 }
        END { emit() }
    ' | LC_ALL=C sort
}

manifest=$(read_manifest "$repo/$name.db") || die "cannot read the package database"
files_manifest=$(read_manifest "$repo/$name.files") || die "cannot read the file database"
[[ $manifest == "$files_manifest" ]] || die "package and file databases differ"

package_count=0
declare -A seen=()
while IFS=$'\t' read -r archive expected_sum expected_sig; do
    [[ $archive =~ ^[a-zA-Z0-9_@.+-]+\.pkg\.tar\.zst$ ]] || die "invalid package filename: $archive"
    [[ ! -v 'seen[$archive]' ]] || die "duplicate package filename: $archive"
    seen[$archive]=1
    [[ -f $repo/$archive && ! -L $repo/$archive && -s $repo/$archive.sig && ! -L $repo/$archive.sig ]] ||
        die "missing archive or signature for $archive"
    sum=$(sha256sum < "$repo/$archive")
    [[ ${sum%% *} == "$expected_sum" ]] || die "checksum mismatch for $archive"
    signature=$(base64 < "$repo/$archive.sig" | tr -d '\r\n')
    [[ $signature == "$expected_sig" ]] || die "signature mismatch for $archive"
    package_count=$((package_count + 1))
done <<< "$manifest"

archives=("$repo"/*.pkg.tar.zst)
signatures=("$repo"/*.pkg.tar.zst.sig)
(( package_count > 0 && package_count == ${#archives[@]} && package_count == ${#signatures[@]} )) ||
    die "package directory contains archives or signatures missing from the database"
printf 'Validated %s package archives and signatures.\n' "$package_count"
