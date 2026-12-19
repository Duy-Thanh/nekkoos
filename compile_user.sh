#!/usr/bin/env bash
# Compile the Ring-3 programs and the units they share to ELF objects in
# build/user/. -Tlinux only selects the object format and the SysV ABI: nothing
# from the Linux RTL is linked (build.sh uses -nostdlib), so a program that
# starts needing the RTL fails at link time.
set -e
cd "$(dirname "$0")"
mkdir -p build/user
rm -f build/user/*.ppu build/user/*.o

for mod in console_app clock_app kbd_app power_app pci_app fs_client auth_app shell_app login_app ata_app fat16_app acpi_app mouse_app top_app dsrv_app explorer_app stress_app memtest_app isotest_app hvtest_app rpctest_app; do
    echo "[Pascal] Compiling apps/${mod}.pas for x86_64 ELF..."
    fpc -Tlinux -Px86_64 -O1 -CX -Cg -Ur -g- -Si -Sc \
        -Fusrc/apps -Fusrc/kernel/pas -FUbuild/user "src/apps/${mod}.pas"
done
