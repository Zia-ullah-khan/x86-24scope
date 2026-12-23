#!/bin/bash
# Run the 24Scope OS headless under QEMU as a server.
#
# The OS's web server is forwarded to 127.0.0.1:8091 only, so the outside
# world reaches it through Caddy (HTTPS), never directly. Logs from the OS go
# to build/serial.log. With -no-reboot, a crash makes QEMU exit, so a service
# manager (see deploy/24scope-os.service) can start it again.
#
# Overrides: ISO, QEMU, OVMF_CODE, OVMF_VARS, STATE (default build/),
# LISTEN (default 127.0.0.1),
# MEMORY (default 512M).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ISO="${ISO:-$ROOT/build/24scope.iso}"
QEMU="${QEMU:-qemu-system-x86_64}"
LISTEN="${LISTEN:-127.0.0.1}"
MEMORY="${MEMORY:-512M}"
STATE="${STATE:-$ROOT/build}"

find_first() {
    for f in "$@"; do
        if [ -f "$f" ]; then echo "$f"; return 0; fi
    done
    return 1
}

OVMF_CODE="${OVMF_CODE:-$(find_first \
    /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
    /usr/share/ovmf/OVMF_CODE.fd /usr/share/edk2/ovmf/OVMF_CODE.fd \
    /usr/share/edk2-ovmf/x64/OVMF_CODE.fd /usr/share/qemu/edk2-x86_64-code.fd \
    /usr/local/share/qemu/edk2-x86_64-code.fd /opt/homebrew/share/qemu/edk2-x86_64-code.fd || true)}"
OVMF_VARS="${OVMF_VARS:-$(find_first \
    /usr/share/OVMF/OVMF_VARS_4M.fd /usr/share/OVMF/OVMF_VARS.fd \
    /usr/share/ovmf/OVMF_VARS.fd /usr/share/edk2/ovmf/OVMF_VARS.fd \
    /usr/share/edk2-ovmf/x64/OVMF_VARS.fd /usr/share/qemu/edk2-i386-vars.fd \
    /usr/local/share/qemu/edk2-i386-vars.fd /opt/homebrew/share/qemu/edk2-i386-vars.fd || true)}"

[ -f "$ISO" ] || { echo "ISO not found: $ISO (run build_os.sh, or copy build/24scope.iso here)" >&2; exit 1; }
[ -n "$OVMF_CODE" ] && [ -n "$OVMF_VARS" ] || {
    echo "OVMF firmware not found. Install it (Debian/Ubuntu: apt install ovmf) or set OVMF_CODE / OVMF_VARS." >&2
    exit 1
}
command -v "$QEMU" >/dev/null 2>&1 || [ -x "$QEMU" ] || { echo "QEMU not found: $QEMU" >&2; exit 1; }

# Hardware virtualisation when this machine allows it; much faster than TCG
ACCEL=(-accel tcg)
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    ACCEL=(-accel kvm)
fi

mkdir -p "$STATE"
cp -f "$OVMF_VARS" "$STATE/ovmf-vars-server.fd"     # fresh firmware settings each boot

echo "Starting 24Scope OS: ${ACCEL[1]}, web server on http://$LISTEN:8091/, log $STATE/serial.log"
exec "$QEMU" \
    -machine q35 \
    -cpu max \
    "${ACCEL[@]}" \
    -m "$MEMORY" \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$STATE/ovmf-vars-server.fd" \
    -cdrom "$ISO" \
    -netdev "user,id=net0,hostfwd=tcp:$LISTEN:8091-:8091" \
    -device e1000,netdev=net0 \
    -serial "file:$STATE/serial.log" \
    -display none \
    -monitor none \
    -no-reboot \
    -name "24scope OS"
