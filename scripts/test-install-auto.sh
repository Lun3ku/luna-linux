#!/usr/bin/env bash
# Walks through the installer automatically, taking the default answers.
#
# A regression test: it checks that an installation completes from end to end
# without anyone sitting at the keyboard. The order of keystrokes matches the
# installer's current screens, so adding or removing a screen means fixing this
# file too.
#
# Run it AFTER starting the VM with a clean disk:
#     bash scripts/test-iso.sh --install --vnc --automated  (in one process)
#     bash scripts/test-install-auto.sh                    (in another)
set -euo pipefail

# The lock. Two copies of this script driving the same VM do real damage: the
# keystrokes interleave and a second installer can start. That one reaches
# "sgdisk --zap-all" on the disk the first one has just finished installing to,
# and wipes both copies of the partition table. The system stays on the disk
# in full; the only thing it will not do is boot.
LOCK=/var/luna/auto-install.lock
exec 9>"$LOCK"
flock -n 9 || { echo "Another run is already in progress ($LOCK). Exiting." >&2; exit 1; }

L=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
GUEST_LOG=/var/luna/guest.log
ENCRYPT=${ENCRYPT:-no}
HIBERNATE=${HIBERNATE:-no}
t() { bash "$L/vm-type.sh" "$@" >/dev/null; sleep "${DELAY:-2}"; }

wait_for() {
    local event=$1 timeout=$2 deadline=$((SECONDS + $2))
    while (( SECONDS < deadline )); do
        if [[ -f $GUEST_LOG ]]; then
            if grep -Fq LUNA_TEST_FAILED "$GUEST_LOG"; then
                echo "The guest installer reported failure. See $GUEST_LOG and the guest's /var/log/luna-install.log." >&2
                return 1
            fi
            if grep -Fq "LUNA_TEST_$event" "$GUEST_LOG"; then
                return 0
            fi
        fi
        sleep 1
    done
    echo "Timed out after ${timeout}s waiting for $event. See $GUEST_LOG." >&2
    return 1
}

echo "== waiting for the installer in the automated test VM =="
wait_for READY "${BOOT_WAIT:-300}"
sleep "${DELAY:-2}"

# Both optional screens default to No in the VM.
echo "== walking through the screens (encrypt=$ENCRYPT hibernate=$HIBERNATE) =="
t ret                 # Welcome -> Continue
t ret                 # Keymap  -> us
t ret                 # Region  -> UTC (first entry, the city screen is skipped)
t ret                 # Disk    -> /dev/vda
t ret                 # Scheme  -> auto
t left ret            # Confirm erase -> Erase
if [[ $ENCRYPT == yes ]]; then
    t left ret        # Disk encryption -> Encrypt
    t 'lunacrypt' ret # passphrase
    t 'lunacrypt' ret # passphrase again
else
    t ret             # Disk encryption -> No
fi
if [[ $HIBERNATE == yes ]]; then
    t left ret        # Hibernation -> Enable
else
    t ret             # Hibernation -> Skip
fi
t ret                 # Hostname -> luna
t 'anya' ret          # User
t 'lunatest' ret      # Password
t 'lunatest' ret      # Password again
if [[ ${OFFLINE:-no} == no ]]; then
    t ret             # Kernel  -> linux
    t ret             # Profile -> desktop
fi
# There is no keystroke for the graphics screen on purpose. It only appears on
# a machine with an NVIDIA card, and QEMU has none, so under this test it is
# never shown. To exercise it, run the installer by hand with PCI_DEVICES
# pointed at a fabricated tree of devices - see has_nvidia in luna-install.
wait_for SUMMARY 30
t left ret            # Summary -> Install

echo "== waiting for installation to complete =="
wait_for COMPLETE "${INSTALL_WAIT:-1200}"
sleep "${DELAY:-2}"
t ret                 # Reboot into the installed disk
if [[ $ENCRYPT == yes ]]; then
    echo "== enter the test passphrase at the GRUB prompt to verify first boot =="
fi
wait_for BOOTED "${FIRST_BOOT_WAIT:-300}"
echo "Installation completed and the installed system reached multi-user mode."
