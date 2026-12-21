#!/bin/bash
set -e

# Kill qemu if running to release hdd.img lock
pkill -f qemu-system-x86_64 || true
sleep 1

# Clean up. Deleting the runnable set outright used to mean that a Pascal
# compile failure left no hdd.img and no app binaries behind at all: the
# smoke run then reported "disk image not found", which reads nothing like a
# build error and sends you looking in the QEMU config. The previous artifacts
# are now held aside and put back if this build does not finish, so a failure
# leaves the machine in the state it was in rather than empty.
BUILD_BAK=/tmp/nekkoos-build-backup
rm -rf "$BUILD_BAK"
mkdir -p "$BUILD_BAK"

shopt -s nullglob
STAGED=""
for f in *.exe *.efi *.obj *.bin *.map hdd.img Kernel.exe.mui HV.EXE.mui pubkey.bin; do
    [ -e "$f" ] || continue
    mv "$f" "$BUILD_BAK/" && STAGED="$STAGED $f"
done
if [ -d efi/boot ]; then
    mv efi/boot "$BUILD_BAK/efi_boot" && STAGED="$STAGED efi/boot"
fi
shopt -u nullglob

restore_previous_artifacts() {
    shopt -s nullglob
    for f in "$BUILD_BAK"/*; do
        [ -e "$f" ] || continue
        case "$f" in
            */efi_boot) mv "$f" efi/boot ;;
            *)          mv "$f" . ;;
        esac
    done
    shopt -u nullglob
    rm -rf "$BUILD_BAK"
    echo "[!] Build failed - previous artifacts restored."
}
trap restore_previous_artifacts ERR

rm -rf efi/boot *.pdb *.lib
mkdir -p efi/boot

# =========================================================================
# [NO C#] The tree is Pascal + NASM only. A stray .cs file means someone has
# reintroduced the toolchain this project removed; fail early and say so.
# =========================================================================
STRAY_CS=$(find src -name '*.cs' -print 2>/dev/null || true)
if [ -n "$STRAY_CS" ]; then
    echo "[NO C#] Source files in C# are not allowed (AGENTS.md section 2):"
    echo "$STRAY_CS"
    exit 1
fi

# One linker for every image: lld in link (MSVC-compatible) mode.
LLD="${LLD:-lld-link}"
command -v "$LLD" >/dev/null || { echo "[!] $LLD not found (install the lld package)"; exit 1; }

LD_ELF="${LD_ELF:-ld.lld}"
command -v "$LD_ELF" >/dev/null || { echo "[!] $LD_ELF not found (install the lld package)"; exit 1; }

echo "[1.2/4] Dang build Pascal modules..."
./compile_pascal.sh

echo "[1.5/4] Dang build Kernel (Vi vua) & Apps Ring 3 truoc..."

nasm -f elf64 src/arch/x86_64/Hardware.asm -o build/kernel/Hardware.o
nasm -f bin src/hv/hv_ap_tramp.asm -o build/kernel/hv_ap.bin
nasm -f elf64 src/hv/hv_x86.asm -o build/kernel/hv_x86.o
nasm -f elf64 src/hv/hv_guest.asm -o build/kernel/hv_guest_asm.o
nasm -f win64 src/boot/boot_io.asm -o boot_io.obj
# nasm -f bin src/app.asm -o app.bin
nasm -f bin src/arch/x86_64/smp_x86.asm -o smp.bin
# nasm -f win64 src/app_syscall.asm -o app_syscall.obj

# Kernel.exe is a static-PIE ELF64, pure Pascal + NASM, linked by ld.lld alone. The
# boot loader copies its PT_LOAD segments to a random base and applies the
# R_X86_64_RELATIVE entries (KASLR), then calls the ELF entry point (KernelMain).
KERNEL_OBJS="build/kernel/boot_bundle.o build/kernel/libc.o build/kernel/prng.o build/kernel/kerncrypto.o build/kernel/mm_frame.o build/kernel/mm_space.o build/kernel/uvm.o build/kernel/mm_platform.o build/kernel/pmm.o build/kernel/hv_guest.o build/kernel/kheap.o build/kernel/strandscheduler.o build/kernel/ipc.o build/kernel/termfont.o build/kernel/terminal.o build/kernel/arch_interface.o build/kernel/interrupt_impl.o build/kernel/timer_impl.o build/kernel/platform_impl.o build/kernel/rtc.o build/kernel/fat16.o build/kernel/fpc_runtime.o build/kernel/elf_loader.o build/kernel/program_loader.o build/kernel/syscall_security.o build/kernel/memmap_scan.o build/kernel/scheduler_dispatch.o build/kernel/proc_syscalls.o build/kernel/spinlock.o build/kernel/syscall_core.o build/kernel/syscall_dispatch.o build/kernel/kernel_main.o build/kernel/kernel_core.o build/kernel/scheduler.o build/kernel/ipc_kernel.o build/kernel/power.o build/kernel/console.o build/kernel/input_drv.o build/kernel/scancode.o build/kernel/pci.o build/kernel/kstring.o build/kernel/kstate.o build/kernel/io.o build/kernel/serial.o build/kernel/gdt.o build/kernel/idt.o build/kernel/vmm.o build/kernel/mm_arch.o build/kernel/pic.o build/kernel/pit.o build/kernel/apic.o build/kernel/ioapic.o build/kernel/platform_bootstrap.o build/kernel/interrupt_handlers.o build/kernel/smp.o build/kernel/arch_hal.o build/kernel/syscall_impl.o build/kernel/hardware_checks.o"
"$LD_ELF" -static -pie --no-dynamic-linker -nostdlib --build-id=none -e KernelMain \
    -z max-page-size=4096 -z separate-loadable-segments -z norelro -z noexecstack \
    --image-base=0 -o Kernel.exe build/kernel/Hardware.o build/kernel/hv_guest_asm.o $KERNEL_OBJS

# HV.EXE: the hypervisor, its own static-PIE ELF (no kernel code inside); the boot loader loads and verifies it
# before the kernel and hides it from the kernel with EPT. Optional at run time (needs fw_cfg opt/nekko_hv).
"$LD_ELF" -static -pie --no-dynamic-linker -nostdlib --build-id=none -e HvEntry \
    -z max-page-size=4096 -z separate-loadable-segments -z norelro -z noexecstack \
    --image-base=0 -o HV.EXE build/kernel/hv_x86.o build/kernel/hv_ept.o build/kernel/hv_acpi.o build/kernel/hv_trace.o build/kernel/hv_main.o

# ATA_Driver is Pascal - see LINK_APP below.
# FAT16_Driver is Pascal - see LINK_APP below.
# acpi.exe is Pascal - see the LINK_APP block below.
# Shell.exe is Pascal - see the LINK_APP block below.
# SysLogon.exe is Pascal - see the LINK_APP block below.
# top is Pascal - see LINK_APP below.
# stresstest is Pascal - see LINK_APP below.

# Additional userland apps from build.bat
# dsrv is Pascal - see LINK_APP below.
# Mouse.exe is already Pascal - see the LINK_APP block below.
# explorer is Pascal - see LINK_APP below.

# =========================================================================
# Ring-3 programs: static ELF64, linked at the bottom of the user window by
# ld.lld with their own _start (src/user/x86_64/crt0.asm). They reach the
# kernel with INT 0x80 only, so they share no ABI with it. Segments are
# page-separated so elf_loader can give each one its own permissions. The
# .exe names are what the kernel and shell look up on disk.
# =========================================================================
echo "[*] Linking user programs with ld.lld..."
nasm -f elf64 src/user/x86_64/crt0.asm -o build/user/crt0.o
link_app() {
    local out="$1"; shift
    "$LD_ELF" -static -nostdlib --build-id=none -e _start \
        --image-base=0x400000000000 -z max-page-size=4096 \
        -z separate-loadable-segments -z norelro -z noexecstack \
        --gc-sections -s -o "$out" build/user/crt0.o "$@"
}
link_app Auth.exe   build/user/auth_app.o    build/user/app_api.o build/user/fs_client.o build/user/libc.o build/user/kstring.o build/user/kerncrypto.o
link_app Console.exe build/user/console_app.o build/user/app_api.o build/user/termfont.o
link_app Kbd.exe    build/user/kbd_app.o     build/user/app_api.o build/user/scancode.o
link_app Power.exe  build/user/power_app.o   build/user/app_api.o build/user/kstring.o
link_app Clock.exe  build/user/clock_app.o   build/user/app_api.o build/user/kstring.o
link_app Pci.exe    build/user/pci_app.o     build/user/app_api.o build/user/kstring.o
link_app Mouse.exe   build/user/mouse_app.o   build/user/app_api.o
link_app Shell.exe   build/user/shell_app.o   build/user/app_api.o build/user/fs_client.o build/user/libc.o build/user/kstring.o
# kerncrypto replaces Login.cs's SHA256 shim: login_app calls
# SHA256_Compute_Pas / HexToBytes / BytesToHex / ConstantTimeEq directly.
link_app SysLogon.exe build/user/login_app.o   build/user/app_api.o build/user/fs_client.o build/user/libc.o build/user/kstring.o build/user/kerncrypto.o
# The storage daemons. kstring.o is required throughout for the W() UTF-16
# literal helper; fat16_app additionally needs the kernel-side fat16 unit.
link_app ATA.exe   build/user/ata_app.o   build/user/app_api.o build/user/kstring.o
link_app FAT16.exe build/user/fat16_app.o build/user/app_api.o build/user/libc.o build/user/fat16.o build/user/kstring.o
# GUI and utility apps. stresstest needs no asm obj: the loop is ordinary
# Pascal and the only inline asm left is the deliberate fault injection.
link_app top.exe       build/user/top_app.o       build/user/app_api.o build/user/libc.o
link_app dsrv.exe      build/user/dsrv_app.o      build/user/app_api.o build/user/libc.o
link_app explorer.exe  build/user/explorer_app.o  build/user/app_api.o build/user/fs_client.o build/user/libc.o build/user/kstring.o
link_app memtest.exe   build/user/memtest_app.o   build/user/app_api.o build/user/kstring.o
link_app isotest.exe   build/user/isotest_app.o   build/user/app_api.o build/user/kstring.o
link_app hvtest.exe    build/user/hvtest_app.o    build/user/app_api.o build/user/kstring.o
link_app rpctest.exe   build/user/rpctest_app.o   build/user/app_api.o build/user/kstring.o
link_app stresstest.exe build/user/stress_app.o  build/user/app_api.o build/user/libc.o
link_app acpi.exe       build/user/acpi_app.o      build/user/app_api.o build/user/kstring.o build/user/acpi_parse.o build/user/fpc_runtime.o

echo "[*] Waiting for FS to flush..."
sync
sleep 2

# Check Kernel.exe size (>10KB)
if [ ! -f Kernel.exe ] || [ $(stat -c%s Kernel.exe) -lt 10000 ]; then
  echo "[!] Lỗi: Kernel.exe kích thước quá nhỏ hoặc không tồn tại!"
  exit 1
fi

# Boot bundle: the first servers, loaded into RAM by the boot loader. Its SHA-256
# is patched into Kernel.exe, so this must happen before the kernel is signed.
python3 scripts/make_bundle.py BUNDLE.BIN Kernel.exe \
    ACPI.EXE=acpi.exe KBD.EXE=Kbd.exe POWER.EXE=Power.exe CLOCK.EXE=Clock.exe CONSOLE.EXE=Console.exe PCI.EXE=Pci.exe AUTH.EXE=Auth.exe ATA.EXE=ATA.exe FAT16.EXE=FAT16.exe MOUSE.EXE=Mouse.exe SYSLOGON.EXE=SysLogon.exe SMP.BIN=smp.bin

# Generate RSA-2048 keys and sign Kernel
echo "[*] Generating RSA-2048 Keys and Signing Kernel..."
if [ ! -f private.pem ]; then
  echo "[+] Private Key not found. Generating..."
  openssl genrsa -out private.pem 2048
fi

# Extract modulus -> pubkey.bin (raw big-endian)
openssl rsa -in private.pem -modulus -noout | cut -d'=' -f2 | xxd -r -p > pubkey.bin

# Sign Kernel
openssl dgst -sha256 -sign private.pem -out Kernel.exe.mui Kernel.exe
openssl dgst -sha256 -sign private.pem -out HV.EXE.mui HV.EXE

# Inject the 256-byte public key into src/boot/boot.pas (the declaration must keep
# its trailing { INJECT_PUBKEY } marker; Pascal hex literals use $, not 0x).
python3 - <<'PY'
import sys, re
try:
    b = open('pubkey.bin','rb').read()
except FileNotFoundError:
    print("pubkey.bin not found", file=sys.stderr); sys.exit(1)
if len(b) < 256:
    print("[!] LOI FATAL: pubkey.bin bi thieu byte! Xoa private.pem va build lai!", file=sys.stderr)
    sys.exit(1)
b = b[-256:]
fmt = ', '.join('${:02X}'.format(x) for x in b)
new = f"Boot_PublicKeyN: array[0..255] of Byte = ( {fmt} ); {{ INJECT_PUBKEY }}"
s = open('src/boot/boot.pas','r',encoding='utf-8').read()

pattern = r'Boot_PublicKeyN\s*:\s*array\s*\[\s*0\s*\.\.\s*255\s*\]\s*of\s*Byte\s*=\s*\([\s\S]*?\)\s*;\s*\{\s*INJECT_PUBKEY\s*\}'
s2, n = re.subn(pattern, lambda m: new, s, flags=re.S)
if n == 0:
    print("Failed to inject public key: pattern not found in src/boot/boot.pas", file=sys.stderr); sys.exit(1)
open('src/boot/boot.pas','w',encoding='utf-8').write(s2)
print("[+] Public Key injected successfully into Bootloader Source!")
PY

# Build Bootloader: Pascal + NASM, linked by lld as a UEFI application.
echo "[2/4] Dang build Loader (Stub)..."
./compile_boot.sh
mkdir -p efi/boot
"$LLD" -subsystem:efi_application -entry:NekkoBoot \
    -out:"efi/boot/bootx64.efi" boot_io.obj build/boot.o

# =========================================================================
# [AUTH DB] Sinh PASSWD + SUDOERS truoc khi dong dia.
# Hai file nay chua password hash nen duoc .gitignore -> clone sach khong co.
# build.sh ben duoi se mcopy chung vao ::/ETC, thieu la build fail (set -e).
# File da ton tai thi GIU NGUYEN de khong lam doi mat khau dang chay.
# =========================================================================
echo "[2.5/4] Generating login database (passwd, sudoers)..."
python3 scripts/gen_auth.py

# Create disk image and populate (as in build.bat)
echo "[3/4] Dang che tao o cung Vat Ly Ao (hdd.img) ..."
rm -f hdd.img
dd if=/dev/zero of=hdd.img bs=1024 count=8208 status=none # Lowest common size for UEFI boot (8MB)
mkfs.fat -F 16 hdd.img

mmd -i hdd.img ::/EFI
mmd -i hdd.img ::/EFI/BOOT
mmd -i hdd.img ::/ETC
mmd -i hdd.img ::/HOME

mcopy -i hdd.img passwd ::/ETC/PASSWD
mcopy -i hdd.img sudoers ::/ETC/SUDOERS
mcopy -i hdd.img efi/boot/bootx64.efi ::/EFI/BOOT/
mcopy -i hdd.img Kernel.exe ::/
mcopy -i hdd.img Kernel.exe.mui ::/
mcopy -i hdd.img HV.EXE ::/
mcopy -i hdd.img HV.EXE.mui ::/
mcopy -i hdd.img BUNDLE.BIN ::/
mcopy -i hdd.img acpi.exe ::/
mcopy -i hdd.img Auth.exe ::/
mcopy -i hdd.img ATA.exe ::/
mcopy -i hdd.img FAT16.exe ::/
mcopy -i hdd.img Shell.exe ::/
mcopy -i hdd.img SysLogon.exe ::/
mcopy -i hdd.img dsrv.exe ::/
mcopy -i hdd.img top.exe ::/
mcopy -i hdd.img stresstest.exe ::/
mcopy -i hdd.img Mouse.exe ::/
mcopy -i hdd.img memtest.exe ::/
mcopy -i hdd.img isotest.exe ::/
mcopy -i hdd.img hvtest.exe ::/
mcopy -i hdd.img rpctest.exe ::/
mcopy -i hdd.img explorer.exe ::/

echo "[!] Disk Image created successfully! Syncing I/O..."
sync
sleep 1

# The build got this far, so the staged artifacts can go for good.
trap - ERR
rm -rf "$BUILD_BAK"

rm -rf hdd_img && mkdir -p hdd_img
cp hdd.img ./hdd_img
# qemu-system-x86_64 -machine q35 -smp 2 -device piix3-ide,id=ide -drive file=hdd.img,format=raw,if=none,id=drv0 -device ide-hd,bus=ide.0,drive=drv0 -bios OVMF_X64.fd -net nic -net user -m 4G -fw_cfg name=opt/nekko_key,string="DUY_THANH_IS_THE_KING" -serial stdio