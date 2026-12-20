; hv_ap_tramp.asm - trampoline khởi động lõi phụ cho HV (real mode -> long mode), nạp ở 0x6000 (trang 6).
; Hộp thư ở 0x6F00: [0]=CR3 host (32 bit thấp dùng trước), [8]=địa chỉ hàm 64-bit, [0x10]=stack, [0x18]=chỉ số lõi, [0x20]=ack,
; [0x28]=APIC ID của lõi mà hộp thư này dành cho. Lõi tới muộn (sau khi BSP đã bỏ cuộc và ghi hộp thư cho lõi khác) tự dừng nếu APIC ID
; không khớp, nên không bao giờ dùng nhầm stack/VMCS/chỉ số của lõi khác.
bits 16
org 0x6000
    cli
    cld
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov sp, 0x6000
    mov eax, 1
    cpuid
    shr ebx, 24                 ; APIC ID ban đầu của lõi này
    cmp bl, byte [0x6F28]
    jne .dead16                 ; hộp thư không dành cho tôi (tới muộn): dừng
    lgdt [gdt_desc]
    mov eax, cr0
    or al, 1
    mov cr0, eax
    jmp 0x08:pm
.dead16:
    cli
    hlt
    jmp .dead16
bits 32
pm:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov eax, cr4
    or eax, 0x620               ; PAE + OSFXSR + OSXMMEXCPT
    mov cr4, eax
    mov eax, cr0
    and eax, 0x9FFFFFFB         ; EM = 0; CD = NW = 0 (sau INIT cache bị tắt: chạy cực chậm)
    or eax, 0x22                ; MP, NE
    mov cr0, eax
    mov eax, dword [0x6F00]
    mov cr3, eax
    mov ecx, 0xC0000080
    rdmsr
    or eax, 0x900               ; LME + NXE
    wrmsr
    mov eax, cr0
    or eax, 0x80000000
    mov cr0, eax
    jmp 0x18:lm
bits 64
lm:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    xor ax, ax
    mov fs, ax
    mov gs, ax
    mov rax, qword [0x6F00]
    mov cr3, rax
    mov rsp, qword [0x6F10]
    mov rdi, qword [0x6F18]
    mov rax, qword [0x6F08]
    mov dword [0x6F20], 1       ; ack: đã đọc xong hộp thư
    xor ebp, ebp
    call rax
.halt:
    cli
    hlt
    jmp .halt
align 16
gdt:
    dq 0
    dq 0x00cf9a000000ffff       ; 0x08 code32
    dq 0x00cf92000000ffff       ; 0x10 data
    dq 0x00209a0000000000       ; 0x18 code64
gdt_desc:
    dw gdt_desc - gdt - 1
    dd gdt
