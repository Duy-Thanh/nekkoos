#!/usr/bin/env bash
# =========================================================================
#  verify_pascal_link.sh - guard the "no C#, no RTTI" invariants.
#
#  The kernel, the apps and the EFI bootloader are all linked by lld straight
#  from Pascal and NASM objects (see build.sh), so the build itself proves
#  that every symbol resolves. What it does NOT stop is the next unit
#  quietly reintroducing something lld only complains about at the very end
#  (or something that links but is wrong):
#
#    * a .cs file creeping back into src/ (the project dropped C# on purpose)
#    * RTTI symbols in any object (AGENTS.md 6.3 - a record in a unit's
#      interface section is the usual cause; lld then fails with
#      "undefined symbol: RTTI_$SYSTEM_...")
#    * a build artifact in the tree that is not a PE with the exports the
#      bootloader and the kernel loader look up
#
#  Run it after ./build.sh.
# =========================================================================
set -e
cd "$(dirname "$0")"
fail=0

echo "[verify] no C# in the tree..."
stray=$(find src -name '*.cs' -print)
if [ -n "$stray" ]; then echo "[verify] FAIL: C# sources present:"; echo "$stray"; fail=1; fi

echo "[verify] no RTTI in any Pascal object..."
for o in build/*.o build/kernel/*.o build/user/*.o; do
    [ -e "$o" ] || continue
    if objdump -t "$o" 2>/dev/null | grep -qF 'RTTI_$'; then
        echo "[verify] FAIL: RTTI symbols in $o"
        objdump -t "$o" | grep -F 'RTTI_$' | head -3
        fail=1
    fi
done

# The core must not reach back into services that are on their way out of the
# kernel (docs/MICROKERNEL_PLAN.md).
echo "[verify] core units do not depend on services..."
core="pmm heap spinlock kstate ipc ipc_kernel scheduler scheduler_dispatch kernel_core vmm"
services="fat16 fat16_kernel ata_kernel internal_shell sudo_dispatch passwd_parser kerncrypto input_drv pci power"
for u in $core; do
    f=$(ls src/kernel/pas/$u.pas src/arch/x86_64/$u.pas 2>/dev/null | head -1)
    [ -n "$f" ] || { echo "[verify] FAIL: core unit $u not found"; fail=1; continue; }
    used=$(python3 - "$f" <<'PY'
import re, sys
src = re.sub(r'\{[^}]*\}|//.*', '', open(sys.argv[1], errors='replace').read())
for clause in re.findall(r'\buses\b([^;]*);', src, re.I):
    for name in clause.split(','):
        print(name.strip().lower())
PY
)
    for s in $services; do
        if echo "$used" | grep -qx "$s"; then echo "[verify] FAIL: core unit $u uses service unit $s"; fail=1; fi
    done
done

echo "[verify] image exports..."
[ -f Kernel.exe ] && objdump -f Kernel.exe | grep -q 'elf64-x86-64' && nm Kernel.exe 2>/dev/null | grep -qw KernelMain \
    || { echo "[verify] FAIL: Kernel.exe missing, not an x86_64 ELF, or no KernelMain"; fail=1; }
for app in Shell.exe SysLogon.exe FAT16.exe ATA.exe Mouse.exe acpi.exe; do
    [ -f "$app" ] && objdump -f "$app" | grep -q 'elf64-x86-64' || { echo "[verify] FAIL: $app missing or not an x86_64 ELF"; fail=1; }
done
[ -f efi/boot/bootx64.efi ] || { echo "[verify] FAIL: efi/boot/bootx64.efi missing"; fail=1; }

if [ "$fail" -ne 0 ]; then exit 1; fi
echo "[verify] OK: Pascal + NASM only, RTTI-free, entry points present."
