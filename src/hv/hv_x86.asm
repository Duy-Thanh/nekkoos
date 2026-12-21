; hv_x86.asm - nguyên thủy VT-x cho nekkohv (System V AMD64, giống Hardware.asm).
bits 64
default rel

global Hv_ReadMsr, Hv_WriteMsr, Hv_Cpuid, Hv_ReadCr0, Hv_ReadCr3, Hv_ReadCr4, Hv_WriteCr0, Hv_WriteCr4
global Hv_Sgdt, Hv_Sidt, Hv_ReadSel, Hv_Lar, Hv_Lsl, Hv_Rdtsc, Hv_Halt, Hv_Xsetbv, Hv_Wbinvd
global Hv_SpinTry, Hv_Pause, Hv_AtomicInc
global HvEntry, Hv_EntryRsp
extern HvMain
global Hv_In8, Hv_Out8, Hv_Out16, Hv_Mmio32R, Hv_Mmio32W, Hv_SpinAcquire, Hv_SpinRelease
global Hv_Ud2, Hv_HostStubBase, Hv_Invept, Hv_WriteCr2, Hv_WriteCr3, Hv_CoreIdx, Hv_ApLaunch, Hv_TrampPtr, Hv_TrampLen
global Hv_Vmxon, Hv_Vmxoff, Hv_Vmclear, Hv_Vmptrld, Hv_Vmread, Hv_Vmwrite, Hv_Launch, Hv_ExitEntry
extern Hv_HandleExit
extern Hv_ResumeFailed
extern Hv_HostException
extern Hv_VmFailed

section .text

Hv_In8:   mov edx, edi
    xor eax, eax
    in al, dx
    ret
Hv_Out8:  mov edx, edi
    mov eax, esi
    out dx, al
    ret
Hv_Out16: mov edx, edi
    mov eax, esi
    out dx, ax
    ret
Hv_Mmio32R: mov eax, [rdi]
    ret
Hv_Mmio32W: mov [rdi], esi
    ret
Hv_SpinAcquire:
.try:
    mov eax, 1
    xchg [rdi], eax
    test eax, eax
    jz .got
.wait:
    pause
    cmp dword [rdi], 0
    jne .wait
    jmp .try
.got:
    ret
Hv_SpinTry:
    mov eax, 1
    xchg [rdi], eax
    xor eax, 1          ; 1 nếu lấy được khoá (giá trị cũ 0)
    ret
Hv_Pause:
    pause
    ret
Hv_AtomicInc:               ; (QWord* p): *p += 1 nguyên tử (lock xadd = rào bộ nhớ đầy đủ); trả giá trị mới
    mov eax, 1
    lock xadd [rdi], rax
    add rax, 1
    ret
Hv_SpinRelease:
    mov dword [rdi], 0
    ret

Hv_ReadMsr:                    ; (edi msr) -> rax
    mov ecx, edi
    rdmsr
    shl rdx, 32
    or rax, rdx
    ret
Hv_WriteMsr:                   ; (edi msr, rsi value)
    mov ecx, edi
    mov rax, rsi
    mov rdx, rsi
    shr rdx, 32
    wrmsr
    ret
Hv_Cpuid:                      ; (edi leaf, esi sub, rdx out[4])
    push rbx
    mov r8, rdx
    mov eax, edi
    mov ecx, esi
    cpuid
    mov [r8], eax
    mov [r8+4], ebx
    mov [r8+8], ecx
    mov [r8+12], edx
    pop rbx
    ret
Hv_ReadCr0:  mov rax, cr0
    ret
Hv_ReadCr3:  mov rax, cr3
    ret
Hv_ReadCr4:  mov rax, cr4
    ret
Hv_WriteCr0: mov cr0, rdi
    ret
Hv_WriteCr4: mov cr4, rdi
    ret
Hv_WriteCr2: mov cr2, rdi
    ret
Hv_WriteCr3: mov cr3, rdi
    ret
Hv_CoreIdx:  mov rax, [gs:0]
    ret
Hv_TrampPtr: lea rax, [rel Hv_TrampBlob]
    ret
Hv_TrampLen: lea rax, [rel Hv_TrampEnd]
    lea rcx, [rel Hv_TrampBlob]
    sub rax, rcx
    ret
Hv_Sgdt:     sgdt [rdi]
    ret
Hv_Sidt:     sidt [rdi]
    ret
Hv_ReadSel:                    ; (edi n): 0 cs 1 ss 2 ds 3 es 4 fs 5 gs 6 tr 7 ldtr
    xor eax, eax
    cmp edi, 0
    je .cs
    cmp edi, 1
    je .ss
    cmp edi, 2
    je .ds
    cmp edi, 3
    je .es
    cmp edi, 4
    je .fs
    cmp edi, 5
    je .gs
    cmp edi, 6
    je .tr
    sldt ax
    ret
.cs: mov ax, cs
    ret
.ss: mov ax, ss
    ret
.ds: mov ax, ds
    ret
.es: mov ax, es
    ret
.fs: mov ax, fs
    ret
.gs: mov ax, gs
    ret
.tr: str ax
    ret
Hv_Lar:                        ; (edi sel) -> eax, 0xFFFFFFFF nếu không hợp lệ
    lar eax, di
    jz .ok
    mov eax, 0xFFFFFFFF
.ok: ret
Hv_Lsl:
    lsl eax, edi
    jz .ok
    mov eax, 0xFFFFFFFF
.ok: ret
Hv_Rdtsc:
    rdtsc
    shl rdx, 32
    or rax, rdx
    ret
Hv_Halt:
    cli
.l: hlt
    jmp .l
Hv_Xsetbv:                     ; (edi index, rsi value)
    mov ecx, edi
    mov eax, esi
    mov rdx, rsi
    shr rdx, 32
    xsetbv
    ret
Hv_Wbinvd:
    wbinvd
    ret

; Các lệnh VMX trả 0 nếu thành công, 1 nếu CF/ZF (VMfail).
Hv_Vmxon:
    push rdi
    vmxon [rsp]
    jbe .fail
    add rsp, 8
    xor eax, eax
    ret
.fail:
    add rsp, 8
    mov eax, 1
    ret
Hv_Vmxoff:
    vmxoff
    ret
Hv_Vmclear:
    push rdi
    vmclear [rsp]
    jbe .fail
    add rsp, 8
    xor eax, eax
    ret
.fail:
    add rsp, 8
    mov eax, 1
    ret
Hv_Vmptrld:
    push rdi
    vmptrld [rsp]
    jbe .fail
    add rsp, 8
    xor eax, eax
    ret
.fail:
    add rsp, 8
    mov eax, 1
    ret
Hv_Vmread:                     ; (rdi field) -> rax; thất bại = lỗi HV, không trả rác
    vmread rax, rdi
    jbe .fail
    ret
.fail:
    sub rsp, 8
    xor esi, esi
    call Hv_VmFailed
    jmp Hv_Halt
Hv_Vmwrite:                    ; (rdi field, rsi value) -> 0 ok
    vmwrite rdi, rsi
    jbe .fail
    xor eax, eax
    ret
.fail:
    mov eax, 1
    ret

; Hv_Launch(rdi = đỉnh stack host, rsi = RIP guest, rdx = RSP guest): VMLAUNCH. Guest tiếp tục ở RIP/RSP đã cho (với rax = 1),
; KHÔNG quay lại đây: vùng của HV bị ẩn khỏi guest. Chỉ trả về (1) nếu VMLAUNCH thất bại.
Hv_Launch:
    mov r8, rdx
    mov rax, rsi
    mov edx, 0x681E
    vmwrite rdx, rax
    mov rax, r8
    mov edx, 0x681C
    vmwrite rdx, rax
    pushfq
    pop rax
    mov edx, 0x6820
    vmwrite rdx, rax
    mov rax, rdi
    mov edx, 0x6C14
    vmwrite rdx, rax
    lea rax, [rel Hv_ExitEntry]
    mov edx, 0x6C16
    vmwrite rdx, rax
    mov eax, 1
    vmlaunch
    mov eax, 1
    ret

; Điểm vào của HV.EXE (System V): nhớ RSP lúc vào để guest tiếp tục đúng chỗ bootloader gọi (địa chỉ trả về là RIP guest,
; RSP guest = RSP vào + 8). Bootloader tự giữ/khôi phục thanh ghi (CallHv).
HvEntry:
    mov [rel EntryRsp], rsp
    jmp HvMain
Hv_EntryRsp:
    mov rax, [rel EntryRsp]
    ret

; Mọi VM-exit vào đây: RSP = stack host, các thanh ghi chung còn là của guest.
Hv_ExitEntry:
    push r15
    push r14
    push r13
    push r12
    push r11
    push r10
    push r9
    push r8
    push rdi
    push rsi
    push rbp
    push rbx
    push rdx
    push rcx
    push rax                    ; khung: rax rcx rdx rbx rbp rsi rdi r8..r15 (120 byte)
    mov rbp, rsp
    sub rsp, 512 + 8
    and rsp, -16
    fxsave [rsp]                ; mã Pascal phía host có thể dùng SSE: giữ nguyên trạng thái FPU/XMM của guest
    mov rdi, rbp
    call Hv_HandleExit
    fxrstor [rsp]
    mov rsp, rbp
    pop rax
    pop rcx
    pop rdx
    pop rbx
    pop rbp
    pop rsi
    pop rdi
    pop r8
    pop r9
    pop r10
    pop r11
    pop r12
    pop r13
    pop r14
    pop r15
    vmresume
    call Hv_ResumeFailed
    jmp Hv_Halt

; Hv_Invept(type, desc): xoá TLB EPT (type 2 = toàn cục).
Hv_Invept:
    invept rdi, [rsi]
    jbe .fail
    ret
.fail:
    sub rsp, 8
    mov esi, 1
    call Hv_VmFailed
    jmp Hv_Halt

; IDT host: mỗi vector một đoạn mã 16 byte (Hv_HostStubs + vec*16) đẩy mã lỗi giả (nếu CPU không đẩy) và số vector, rồi vào
; Hv_HostCommon. Khung lúc vào Hv_HostException: [vec][err][rip][cs][rflags][rsp][ss]. Lỗi trong chính HV không phục hồi được.
%macro HOSTSTUB 1
    align 16
%if %1 = 8 || %1 = 10 || %1 = 11 || %1 = 12 || %1 = 13 || %1 = 14 || %1 = 17 || %1 = 21 || %1 = 29 || %1 = 30
    push qword %1
    jmp Hv_HostCommon
%else
    push qword 0
    push qword %1
    jmp Hv_HostCommon
%endif
%endmacro
    align 16
Hv_HostStubs:
%assign v 0
%rep 256
    HOSTSTUB v
%assign v v+1
%endrep
Hv_Ud2:                        ; chỉ để kiểm đường lỗi của chính HV (lệnh COM2 `hostfault`)
    ud2
Hv_HostStubBase:
    lea rax, [rel Hv_HostStubs]
    ret
Hv_HostCommon:
    cli
    mov rdi, [rsp]              ; vector
    mov rsi, [rsp+8]            ; mã lỗi (hoặc 0)
    mov rdx, [rsp+16]           ; RIP
    mov rcx, [rsp+24]           ; CS
    mov r8,  [rsp+32]           ; RFLAGS
    mov r9,  [rsp+40]           ; RSP của kẻ gây lỗi
    and rsp, -16                ; căn 16 trước lời gọi System V (CPU chỉ căn khi vào, nên tự làm)
    call Hv_HostException
    jmp Hv_Halt

; Hv_ApLaunch(rdi = đỉnh stack host): lõi phụ; VMCS đã có sẵn trạng thái guest. Chỉ trả về (1) nếu VMLAUNCH thất bại.
Hv_ApLaunch:
    mov rax, rdi
    mov edx, 0x6C14
    vmwrite rdx, rax
    lea rax, [rel Hv_ExitEntry]
    mov edx, 0x6C16
    vmwrite rdx, rax
    vmlaunch
    mov eax, 1
    ret

section .rodata
Hv_TrampBlob:
    incbin "build/kernel/hv_ap.bin"
Hv_TrampEnd:

section .bss
EntryRsp: resq 1
