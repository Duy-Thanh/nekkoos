#!/usr/bin/env bash
# Script to compile Pascal modules to object files for linking with bflat

set -e

# Đảm bảo thư mục build tồn tại
mkdir -p build

# -Ur marks units as release units, which FPC never recompiles on its own. A stale
# .ppu would silently hide an interface change ("Identifier not found" on a
# symbol that plainly exists), so always start from a clean slate.
rm -f build/*.ppu

# ==========================================================================
# [DANH SÁCH MODULE] Thêm module Pascal mới vào đây khi port thêm.
# ==========================================================================
# Đường dẫn nguồn theo module (arch_interface sống ở src/arch/, còn lại ở src/kernel/pas/)
mod_src() {
    case "$1" in
        arch_interface) echo "src/arch/$1.pas" ;;
        gdt|idt|vmm|mm_arch|rtc|apic|ioapic|pit|pic|smp|platform_bootstrap)
            echo "src/arch/x86_64/$1.pas" ;;
        power|input_drv|pci) echo "src/drivers/$1.pas" ;;
        hv_vmx|hv_ept|hv_trace|hv_acpi|hv_main) echo "src/hv/$1.pas" ;;
        *)              echo "src/kernel/pas/$1.pas" ;;
    esac
}

# caps.pas holds constants only: FPC emits no object for it, so it is not listed here
# (or linked); units that `uses caps` compile it on demand.
PASCAL_MODULES=(boot_bundle libc kstring kstate prng kerncrypto mm_frame mm_space uvm pmm hv_guest hv_ept hv_trace hv_acpi hv_main kheap strandscheduler ipc termfont terminal arch_interface fat16 fpc_runtime elf_loader program_loader syscall_security memmap_scan scheduler_dispatch acpi_parse proc_syscalls spinlock syscall_core syscall_dispatch kernel_main kernel_core scheduler ipc_kernel power console input_drv scancode pci io serial)
ARCH_X86_64_MODULES=(mm_platform interrupt_impl rtc timer_impl platform_impl gdt idt vmm mm_arch pic pit apic ioapic platform_bootstrap interrupt_handlers smp syscall_impl hardware_checks arch_hal)

# The kernel is a static-PIE ELF64 (System V ABI): -Tlinux only picks the object
# format and calling convention, nothing of the Linux RTL is linked. -Cg makes the
# code position independent so the boot loader can slide it (KASLR).
KFLAGS=(-Tlinux -Px86_64 -O1 -CX -Cg -Ur -g- -Si -Sc
        -Fusrc/kernel/pas -Fusrc/arch -Fusrc/arch/x86_64 -Fusrc/arch/hal -Fusrc/drivers -Fusrc/hv
        -FUbuild/kernel)
mkdir -p build/kernel
rm -f build/kernel/*.ppu build/kernel/*.o

for mod in "${PASCAL_MODULES[@]}"; do
    echo "[Pascal] Compiling ${mod}.pas for x86_64 ELF..."
    fpc "${KFLAGS[@]}" "$(mod_src "${mod}")"
done
for mod in "${ARCH_X86_64_MODULES[@]}"; do
    echo "[Pascal] Compiling arch/x86_64/${mod}.pas for x86_64 ELF..."
    fpc "${KFLAGS[@]}" "src/arch/x86_64/${mod}.pas"
done

for mod in "${PASCAL_MODULES[@]}" "${ARCH_X86_64_MODULES[@]}"; do
    [ -f "build/kernel/${mod}.o" ] || { echo "[Pascal] x Compilation failed: ${mod}"; exit 1; }
done
echo "[Pascal] All kernel modules compiled."

./compile_user.sh
