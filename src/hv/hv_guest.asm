; Phía kernel (guest) của nekkohv: nhận diện HV và gọi hypercall. Kernel không cần biết gì khác về HV.
bits 64
global Hv_Hypercall
section .text
; Hv_Hypercall(op, a, b, c, d) -> rax. rax=op, rdi=a, rsi=b, rdx=c, rcx=d.
Hv_Hypercall:
    mov rax, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    vmcall
    ret
global Hg_Cpuid
; Hg_Cpuid(leaf edi, out rsi -> eax,ebx,ecx,edx)
Hg_Cpuid:
    push rbx
    mov eax, edi
    xor ecx, ecx
    cpuid
    mov [rsi], eax
    mov [rsi+4], ebx
    mov [rsi+8], ecx
    mov [rsi+12], edx
    pop rbx
    ret
