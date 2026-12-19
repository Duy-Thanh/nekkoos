; =========================================================================
; NekkoOS - A 64-bit x86-64 Educational Operating System
; Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
; Licensed under the GNU General Public License v3.0 (GPLv3)
; =========================================================================

; =========================================================================
; NEKKO OS - BOOTLOADER I/O PORT AL
; Chỉ chứa đúng 2 hàm Out8 và In8 cho cổng Serial. Cấm nhét thêm rác!
; =========================================================================
bits 64

global Out8
global In8
global CallKernel
global CallHv

section .text

Out8:
    mov al, dl
    mov dx, cx
    out dx, al
    ret

In8:
    mov dx, cx
    in al, dx
    ret

; void CallKernel(void *entry /*rcx*/, void *bootInfo /*rdx*/)
; The loader is a Win64 (UEFI) image, the kernel is System V: move the argument
; into RDI and keep the stack 16-byte aligned at the call. KernelMain never returns.
CallKernel:
    sub rsp, 8
    mov rdi, rdx
    call rcx
.halt:
    cli
    hlt
    jmp .halt

; QWord CallHv(void *entry /*rcx*/, QWord op /*rdx*/, void *params /*r8*/)
; Gọi HvEntry (System V) từ trình nạp Win64; trả rax. Mọi thanh ghi mà Win64 bắt giữ nguyên (rbx rsi rdi rbp r12-r15, xmm6-15)
; được cất trên stack của trình nạp và nạp lại sau lời gọi. Quan trọng: khi HV ảo hoá, guest tiếp tục ngay sau lệnh `call`
; này (RAX = 1) với các thanh ghi tuỳ ý, và chính đoạn nạp lại này dựng lại trạng thái đúng.
CallHv:
    push rbx
    push rsi
    push rdi
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168                    ; 160 byte cho xmm6-15 + 8 để căn 16
    movups [rsp +   0], xmm6
    movups [rsp +  16], xmm7
    movups [rsp +  32], xmm8
    movups [rsp +  48], xmm9
    movups [rsp +  64], xmm10
    movups [rsp +  80], xmm11
    movups [rsp +  96], xmm12
    movups [rsp + 112], xmm13
    movups [rsp + 128], xmm14
    movups [rsp + 144], xmm15
    mov rbx, rcx
    mov rdi, rdx
    mov rsi, r8
    call rbx
    movups xmm6,  [rsp +   0]
    movups xmm7,  [rsp +  16]
    movups xmm8,  [rsp +  32]
    movups xmm9,  [rsp +  48]
    movups xmm10, [rsp +  64]
    movups xmm11, [rsp +  80]
    movups xmm12, [rsp +  96]
    movups xmm13, [rsp + 112]
    movups xmm14, [rsp + 128]
    movups xmm15, [rsp + 144]
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rdi
    pop rsi
    pop rbx
    ret
