#!/usr/bin/env bash
# Collect and sign a complete installation and update repository on LunaBuild.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
destination=${1:?usage: sudo bash scripts/build-offline-repo.sh NEW_DIRECTORY}
destination=$(realpath -m -- "$destination")
[[ $EUID -eq 0 ]] || { echo "Run as root inside LunaBuild." >&2; exit 1; }
[[ ! -e $destination ]] || { echo "The output directory already exists." >&2; exit 1; }
exec 9>/run/lock/luna-repository.lock
flock -x 9

stage=$(mktemp -d -- "$(dirname -- "$destination")/.luna-offline.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
chmod 755 "$stage"
install -d "$stage"/{db,repo}
mapfile -t targets < "$root/offline/targets"
targets+=(intel-ucode amd-ucode)
pac=(pacman --config "$root/iso/pacman.conf" --dbpath "$stage/db"
     --logfile "$stage/pacman.log" --cachedir "$stage/repo" --noconfirm)

"${pac[@]}" -Sy
"${pac[@]}" -Sp --print-format '%f|%g|%h|%l' -- "${targets[@]}" > "$stage/manifest"
echo "Collecting $(wc -l < "$stage/manifest") signed packages."
# Reuse the host's cache or a previous offline bundle. Pacman checks the
# staged archives against the same snapshot used for dependency resolution.
while IFS='|' read -r archive signature hash url; do
    [[ $archive =~ ^[a-zA-Z0-9_@.:+-]+\.pkg\.tar\.zst$ ]] ||
        { echo "Unexpected package filename: $archive" >&2; exit 1; }
    cached="/var/cache/pacman/pkg/$archive"
    if [[ -n ${LUNA_OFFLINE_CACHE:-} && -f $LUNA_OFFLINE_CACHE/${archive//:/_epoch_} ]]; then
        cached="$LUNA_OFFLINE_CACHE/${archive//:/_epoch_}"
    fi
    if [[ -f $cached && $hash =~ ^[[:xdigit:]]{64}$ ]]; then
        # A rebuilt package can share the same filename with a cached one.
        # Let Pacman fetch the current archive when that content differs.
        if printf '%s  %s\n' "$hash" "$cached" | sha256sum --quiet --strict -c --status -; then
            cp --reflink=auto -- "$cached" "$stage/repo/$archive"
        fi
    fi
done < "$stage/manifest"
"${pac[@]}" -Sw -- "${targets[@]}"

while IFS='|' read -r archive signature hash url; do
    if [[ -z $signature || $signature == '(null)' ]]; then
        curl --fail --silent --show-error --location --retry 3 "$url.sig" -o "$stage/repo/$archive.sig"
    else
        printf '%s' "$signature" | base64 -d > "$stage/repo/$archive.sig"
    fi
    [[ $hash =~ ^[[:xdigit:]]{64}$ ]]
    printf '%s  %s\n' "$hash" "$stage/repo/$archive"
done < "$stage/manifest" > "$stage/checksums"
sha256sum --quiet --strict -c "$stage/checksums"

repo=$stage/repo
# Pacman reads the archive name from the database, and the package version
# from .PKGINFO. Keep epoch-bearing packages usable on Windows USB media.
for archive in "$repo"/*:*.pkg.tar.zst; do
    [[ -f $archive ]] || continue
    filename=${archive##*/}
    portable=$repo/${filename//:/_epoch_}
    [[ ! -e $portable ]] || { echo "Duplicate portable package filename: $portable" >&2; exit 1; }
    mv -- "$archive" "$portable"
    mv -- "$archive.sig" "$portable.sig"
done
repo-add -q --include-sigs "$repo/luna-offline.db.tar.gz" "$repo"/*.pkg.tar.zst
fingerprint=$(cut -d: -f1 "$root/pkg/luna-keyring/luna-trusted")
for database in db files; do
    # Real files keep the bundle usable on FAT, exFAT and NTFS USB drives.
    rm -f -- "$repo/luna-offline.$database"
    mv -- "$repo/luna-offline.$database.tar.gz" "$repo/luna-offline.$database"
    sudo -u builder gpg --batch --local-user "$fingerprint" --output - --detach-sign \
        < "$repo/luna-offline.$database" > "$repo/luna-offline.$database.sig"
    gpgv --keyring "$root/pkg/luna-keyring/luna.gpg" \
        "$repo/luna-offline.$database.sig" "$repo/luna-offline.$database"
done
bash "$root/scripts/check-repo.sh" "$repo" luna-offline

# Test the resulting repo with signed databases required and networking absent.
sed "s|file:///run/luna-offline-repo|file://$repo|" \
    "$root/pkg/luna-offline/pacman-offline.conf" > "$stage/offline.conf"
install -d "$stage/verify"
unshare --net -- pacman --config "$stage/offline.conf" --dbpath "$stage/verify" \
    --logfile "$stage/pacman.log" --cachedir "$repo" --noconfirm -Syw -- "${targets[@]}"
mv --no-clobber --no-target-directory -- "$repo" "$destination"
[[ ! -e $repo ]] || { echo "The output directory was created by another process." >&2; exit 1; }
du -sh -- "$destination"
