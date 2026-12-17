; Entry point of every x86_64 user program. The kernel starts the thread here
; with a fresh stack; AppMain is an ordinary SysV function.
bits 64
default rel
global _start
extern AppMain

section .text
_start:
    and rsp, -16            ; SysV: rsp is 16-byte aligned at a call
    xor ebp, ebp
    call AppMain
    xor eax, eax            ; SYS_EXIT if AppMain ever returns
    int 0x80
.hang:
    jmp .hang

section .note.GNU-stack noalloc noexec nowrite progbits
