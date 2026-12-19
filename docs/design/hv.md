# Đặc tả H1: hypervisor mỏng `nekkohv`

Trạng thái: **bản nháp để duyệt**, 2026-12-18. Kế hoạch tổng: [OVERHAUL_PLAN.md](../OVERHAUL_PLAN.md) §3b.

## 1. Mục tiêu và không-mục-tiêu

**Mục tiêu**
1. **Kính lúp gỡ lỗi:** quan sát kernel từ dưới lên mà không đổi timing của nó: ghi vết VM-exit, bắt ghi vào địa chỉ chọn trước (EPT), dump trạng thái ở triple fault.
2. **Lớp bảo vệ:** EPT làm mã kernel và bảng trang chỉ-đọc đối với chính kernel (H4).
3. **Kênh tương tác:** điều khiển và đọc trạng thái guest từ ngoài.

**Không-mục-tiêu**
- Không chạy nhiều guest, không ảo hoá thiết bị, không lập lịch: **một guest, truyền thẳng (passthrough)**. Guest thấy đúng phần cứng thật trừ vùng của HV.
- Không bao giờ là điều kiện để kernel chạy: không có HV (hoặc CPU không hỗ trợ) thì bootloader gọi thẳng kernel như hiện nay.
- Không sửa kernel để chạy được dưới HV, ngoài hypercall tuỳ chọn (§7). Kernel không biết HV tồn tại trừ khi chủ động hỏi.

## 2. Hình dạng

- Ảnh riêng `HV.EXE` (ELF64 static, Pascal + NASM, build bằng lld như mọi ảnh khác), đóng gói vào bundle và **ký cùng khoá** với kernel. Bootloader từ chối nếu chữ ký sai.
- Bộ nạp (`boot.pas`) sau `ExitBootServices` gọi `Hv_Enter(kernelEntry, bootInfo)` thay vì `CallKernel` nếu: (a) bundle có `HV.EXE` hợp lệ, (b) CPUID báo VMX (hoặc SVM), (c) không có cờ tắt (fw_cfg `opt/nekko_nohv`). Thất bại ở bất kỳ bước nào **trước `VMLAUNCH`** thì HV trả quyền và bộ nạp gọi kernel trần.
- **Ảo hoá tại chỗ** (virtualize-in-place): `Hv_Enter` bật VMX, dựng VMCS với trạng thái guest = đúng trạng thái CPU hiện tại (CR0/3/4, GDT, IDT, thanh ghi đoạn, RFLAGS, RSP), `VMLAUNCH` rồi guest chạy tiếp `CallKernel(entry, bootInfo)`. Host có CR3, GDT, IDT, stack riêng nằm trong vùng của HV.
- Vùng HV: **16 MiB + 4 MiB vòng ghi vết**, do bộ nạp cắt khỏi bản đồ bộ nhớ (loại RESERVED với kernel) **trước** khi đưa bản đồ cho `Pmm_Init`. EPT không map vùng này vào guest nên kernel không đọc/ghi được.

## 3. Phần cứng (`hv_arch`)

Giao diện `hv_arch` tách phần phụ thuộc kiến trúc: `Hva_Probe`, `Hva_EnableHost`, `Hva_SetupGuest`, `Hva_Run`, `Hva_Translate` (GVA→GPA). Bản đầu: **Intel VT-x + EPT** (máy dev có VT-x, nested KVM bật). SVM/NPT, ARM64 EL2, RISC-V H là H5.

## 4. Cấu hình VMCS (chọn để HV gần như vô hình)

| Điều khiển | Chọn |
|---|---|
| Ngắt ngoài / NMI | **không thoát**: guest tự nhận ngắt qua IDT của nó (APIC thật) |
| Thoát bắt buộc | CPUID, XSETBV, INVD, VMX instructions (tiêm #UD), triple fault, EPT violation, INIT/SIPI |
| MSR | bitmap: truyền thẳng, chỉ bắt các MSR liên quan VMX/IA32_FEATURE_CONTROL (cho thấy VMX bị khoá) |
| I/O | bitmap truyền thẳng; HV giữ **COM2 (0x2F8)** cho kênh điều khiển và ẩn khỏi guest |
| Exception bitmap | tắt mặc định; bật #PF/#GP/#DF ở chế độ ghi vết (`trace=full`) |
| EPT | ánh xạ đồng nhất toàn bộ RAM bằng trang 2 MiB/1 GiB, trừ vùng HV; quyền mặc định RWX |
| TSC | không offset; thời gian chạy HV không được che (chấp nhận độ trễ đo được) |
| CPUID | bật bit "hypervisor present" (leaf 1 ECX[31]) và leaf 0x40000000 = chữ ký `NekkoHV`; còn lại truyền thẳng |

**Triple fault** (exit reason 2) là ca then chốt: HV dừng guest, in toàn bộ thanh ghi + 64 mục vết cuối + 256 byte quanh RSP/RIP ra COM2 và vòng ghi vết, rồi tuỳ cấu hình `halt` hoặc `reset`. Đây là cách trả lời thẳng cho "reset im lặng".

## 5. Đa lõi (khó nhất, làm theo hai chặng)

INIT/SIPI của guest không thể truyền thẳng khi BSP đã ở VMX.
- **H2a:** guest chỉ thấy 1 lõi (HV ẩn các lõi phụ khỏi MADT bằng cách sửa bản sao bảng ACPI trong vùng guest, hoặc cờ `opt/nekko_hvup`). Chạy đủ `make test` ở chế độ 1 lõi.
- **H2b:** HV tự khởi động mọi AP từ MADT lúc vào, mỗi AP `VMXON` và đỗ ở activity state *wait-for-SIPI*. Khi guest ghi ICR gửi INIT/SIPI (bắt bằng EPT trên trang APIC hoặc MSR bitmap x2APIC), HV phát lại SIPI cho VMCS của AP tương ứng: đặt CS:IP của AP theo vector rồi cho chạy. AP có VMCS và vòng thoát riêng, dùng chung EPT.

## 6. Công cụ gỡ lỗi

- **Vòng ghi vết** (4 MiB, mục 32 byte: TSC, lõi, lý do thoát, RIP, đối số): ghi bởi HV, kernel không thấy, không đổi timing của kernel ngoài chi phí VM-exit (và chỉ các thoát bắt buộc).
- **Watchpoint EPT:** `watch <gpa> <len> [w|rw]` đặt trang chứa vùng đó thành chỉ-đọc/không truy cập trong EPT. Khi vi phạm: HV ghi (RIP, lõi, GVA, giá trị trước), đặt cờ MTF, cho một lệnh chạy với trang tạm ghi được, thoát MTF, ghi **giá trị sau**, khoá lại. Không cần giải mã lệnh. Chỉ log khi vùng quan tâm thực sự bị ghi (lọc theo offset), nên chi phí là một cặp thoát cho mỗi ghi vào cùng trang.
- **Lệnh trên COM2** (dòng văn bản): `status`, `regs`, `trace [n]`, `watch`, `unwatch`, `dump <gpa> <len>`, `stop`, `go`, `translate <cr3> <gva>`, `mode trace=off|exits|full`.
- **Dùng cùng QEMU:** QEMU `-serial` thêm COM2 ra socket/file; `hunt.py` điều khiển cả hai: khi dấu hiệu bắt được thì gửi `stop`+`regs`+`trace` cho HV và `dump-guest-memory` cho QEMU.
- **Tìm bảng thread khi cần watch `Rsp`:** qua hypercall (§7) hoặc `translate` từ ký hiệu kernel trong ảnh (địa chỉ nạp kernel in ra ở dòng `[BOOT] kernelBase`).

## 7. Hypercall tuỳ chọn (kernel → HV)

Kernel chỉ gọi khi CPUID leaf 0x40000000 báo `NekkoHV`. `VMCALL` với RAX = số: 1 `Annotate(ptr,len)` (kernel gửi dòng chữ vào vòng ghi vết, ví dụ ranh giới chuyển ngữ cảnh), 2 `RegisterRegion(kind, gpa, len)` (khai bảng thread, vùng stack để HV tự watch), 3 `ProtectRange(gpa, len, perm)` (H4: khoá mã/bảng trang). Không có HV thì kernel không gọi (kiểm tra CPUID trước); `VMCALL` mà không có HV là #UD nên không bao giờ gọi mù.

## 8. Bảo mật của chính HV

- Bề mặt tấn công nhỏ: không phân tích dữ liệu guest ngoài thanh ghi và các cấu trúc kiểm chứng được; lệnh COM2 chỉ nhận khi bật `opt/nekko_hvdebug` (mặc định tắt trên bản release; bản release chỉ giữ vết + bảo vệ EPT).
- Không tin con trỏ guest: mọi đọc bộ nhớ guest qua `Hva_Translate` + kiểm biên GPA nằm trong RAM guest, không trong vùng HV.
- Mã HV nằm trong vùng ẩn khỏi guest; EPT của HV không cho guest ghi vào bảng EPT.
- Tuân quy tắc chung: không RTL, không RTTI, `{$TYPEINFO OFF}`, record trong `implementation`.

## 9. Kiểm chứng

| Lớp | Cách |
|---|---|
| Lõi thuần (host test, FPC native) | trình dựng bảng EPT (map/unmap/đổi quyền, tách 2 MiB), vòng ghi vết (đầy, vòng quanh), bộ phân tích lệnh COM2, bộ lọc watchpoint |
| QEMU+KVM nested (`-cpu host`) | `make test` toàn bộ với `HV=1`: kết quả phải **giống hệt** không HV; thêm `hv_test.py`: CPUID thấy `NekkoHV`, HV ẩn khỏi guest (đọc vùng HV bằng `MapPhys` bị từ chối/trả 0), triple fault gây ra có chủ ý (kernel test) được HV bắt và in trạng thái, watchpoint bắt đúng một ghi cố ý |
| Trong suốt | cùng chuỗi test với và không có HV; so thời gian boot (ngưỡng chấp nhận ≤ 1,5×) |
| Lùi an toàn | bundle không có `HV.EXE`, chữ ký sai, CPU không VMX, `opt/nekko_nohv`: tất cả phải boot kernel trần |

## 10. Cách làm và thứ tự

H2a (1 lõi, passthrough, ghi vết, bắt triple fault) → H3 (watchpoint EPT + COM2 + `hunt.py` nối HV) → H2b (đa lõi) → H4 (hypercall bảo vệ, cần R2). H2a và H3 đủ để trả lời các câu hỏi gỡ lỗi hiện tại, nên làm trước H2b.

## 11. Câu hỏi mở

1. Vùng HV 16 + 4 MiB đã đủ? (Ước tính: bảng EPT 2 MiB cho 4 GiB ≈ 12 KiB; stack, VMCS, mã vài trăm KiB; phần còn lại là vòng vết.)
2. COM2 hay một cổng riêng bằng MMIO/PCI cho kênh điều khiển trên máy thật không có COM2? (Bản dev dùng COM2; máy thật sẽ cần UART khác — hoãn tới H5.)
3. Có cần đường tải HV lúc kernel đã chạy (late launch) để bật khi gặp lỗi? Đề xuất: không, vì mất trạng thái lúc boot.

## 12. Trạng thái triển khai (cập nhật 2026-12-19)

Đã làm đúng spec (§2, §5):
- **Ảnh riêng `HV.EXE`** (ELF static-PIE, `-e HvEntry`), ký riêng (`HV.EXE.mui`, cùng khoá với kernel), do `boot.pas` nạp
  và kiểm chữ ký TRƯỚC kernel. Thiếu file hoặc chữ ký sai ⇒ in `[BOOT] HV.EXE khong hop le` và boot trần (HV không bao giờ là điều kiện boot).
  Đã thử sửa 1 byte: bị từ chối, kernel vẫn lên login.
- **Giao thức loader ⇄ HV:** `HvEntry(0, params)` (trước ExitBootServices) trả số trang HV cần (0 = không chạy: không có
  `opt/nekko_hv`, CPU thiếu VMX/EPT/…); loader cấp ảnh + vùng làm bộ nhớ `EfiReservedMemoryType` dưới 4 GiB (kernel thấy là RESERVED, không bao giờ cấp lại);
  `HvEntry(1, params)` sau ExitBootServices: ảo hoá mọi lõi tại chỗ, guest tiếp tục NGAY SAU lệnh gọi (`CallHv` trong `boot_io.asm` giữ/khôi phục
  mọi thanh ghi Win64 nên guest dựng lại đúng trạng thái). Ảnh và vùng của HV bị ẩn khỏi guest bằng EPT.
- **Đa lõi (H2b):** HV tự đánh thức lõi phụ bằng INIT + một SIPI tới trampoline (`hv_ap_tramp.asm`, 0x6000, loader xin bằng AllocateAddress; không xin được ⇒ chỉ ảo hoá lõi khởi động),
  mỗi lõi VMXON + VMCS riêng ở trạng thái chờ-SIPI (unrestricted guest); SIPI/INIT của kernel thành VM-exit, HV đặt lại trạng thái real mode.
  Bit IA-32e của VM-entry được đồng bộ với EFER.LMA ở mỗi exit. Bản đồ lõi từ MADT (`hv_acpi.pas`, chỉ xAPIC).
- **Kernel không còn chứa mã HV:** chỉ `hv_guest.pas` (CPUID 0x40000000 = "NekkoHV" ⇒ đăng ký hook, gọi hypercall `VMCALL`).

Khác với phần H3 ban đầu (đã thiết kế lại): thay vì watchpoint EPT cho mọi ghi (quá chậm dưới KVM lồng), HV là **flight recorder**: ghi mọi lần nạp CR3,
bắt #PF của user-mode và #GP, in dump (có ngữ cảnh 32 lần chuyển gần nhất) rồi tiêm lại ngoại lệ. Watchpoint EPT còn, nhưng chỉ khi có `opt/nekko_hvwatch`.

- **Kênh lệnh COM2 (xong):** chỉ khi có `opt/nekko_hvdebug` (không có thì COM2 không bị đụng và đồng hồ ưu tiên không bật). Thăm dò bằng VMX-preemption timer
  (~mỗi vài trăm µs, mọi lõi). Lệnh: `help status regs trace [n] translate <va> dump <pa> [len] stop go`; `dump` từ chối vùng/ảnh của HV; `regs` trả
  trạng thái của lõi vừa thăm dò; `stop` giữ mọi lõi ở lần exit đồng hồ kế tiếp tới khi `go`. Test: `test/automation/hv_debug_test.py` (trong `make test`).
  Dùng: QEMU `-serial unix:/tmp/hv.sock,server=on,wait=off` (cổng nối tiếp thứ hai) + `-fw_cfg name=opt/nekko_hvdebug,string=1`.

Còn thiếu so với spec:
- Kênh COM2: không có lệnh `watch`/`mode` (watch chỉ qua `opt/nekko_hvwatch` + hypercall).
- **Hypercall 1, 2 (xong):** `Annotate(ptr,len≤32)` ghi chữ vào vòng vết (lệnh COM2 `notes`; kernel ghi `kernel: memory ready` lúc khởi động); `RegisterRegion(kind,gpa,len)` với kind 1 = ngăn xếp kernel (scheduler khai mỗi lần tạo thread): flight dump và `regs` ghi RIP/RSP nằm trong vùng nào (bắt đúng kiểu lỗi 'RIP nằm trong ngăn xếp'); lệnh `regions`. Vùng có thể cũ nếu ngăn xếp đã được trả. Hypercall 4 (bảng thread) chạy tốt: lệnh COM2 `threads` và flight dump liệt kê thread (đã kiểm trong `hv_debug_test.py`).
- RISC-V/ARM64 (H5), lõi x2APIC (HV quay về chỉ ảo hoá lõi khởi động).

Lỗi kernel đã lộ nhờ HV: `Vmm_MapPageIn` coi lá 2 MiB/1 GiB là bảng trang (ghi PTE vào RAM thật). Đã sửa.

### 12.1 Rà soát toàn bộ (2026-12-19): đã sửa

- Đa lõi: `INVEPT` chỉ xoá TLB lõi hiện tại ⇒ mỗi lần đổi bảng EPT tăng một "thế hệ", mỗi lõi tự `INVEPT` ở exit kế tiếp (watch/COM2 bật thêm đồng hồ ưu tiên để mọi lõi thoát đều đặn).
- Trạng thái lõi phụ: trước đây "đang vào VMX" bị đọc như thành công; nay lõi đặt 3 ngay trước `VMLAUNCH` (hỏng thì tự đổi 2). `IcrSend` có giới hạn thời gian. Trampoline xoá CD/NW (sau INIT cache tắt ⇒ chạy cực chậm).
- Bảng trang host: trang 2 MiB không thuộc RAM (APIC, MMIO) nay là PCD|PWT (không cache); trước đây tất cả WB.
- Mất sự kiện: exit xảy ra giữa lúc chuyển một ngắt/ngoại lệ mà HV không tiêm gì ⇒ HV tiêm lại sự kiện từ IDT-vectoring info.
- Dump: một khoá màn hình ngăn các lõi in xen kẽ; dump đủ r8–r15, đoạn, GDTR/IDTR, vectoring info, RIP/RSP thuộc vùng nào, 64 byte mã tại RIP và 128 byte stack tại RSP (dịch qua CR3 guest, chỉ đọc RAM thường). `dump`/`translate`/`regs` dùng chung.
- Đọc bộ nhớ guest chỉ khi EPT báo RAM thường (WB, đọc được): không đọc MMIO (đọc có tác dụng phụ) và không đọc vùng HV.
- Guest chạm vùng HV (ảnh/vùng): không dừng cả máy nữa; ghi vết, dump (tối đa 8 lần) và tiêm #GP(0) vào đúng lệnh đó.
- COM2 (0x2F8–0x2FF) bị giấu khỏi guest bằng bitmap I/O khi bật `opt/nekko_hvdebug` (đọc = 0xFF, ghi bị bỏ).
- Đồng hồ ưu tiên không còn ghi vào vòng vết.

### 12.2 Chủ ý khác spec / chưa làm

- **Bật theo opt-in** (`opt/nekko_hv`) thay vì tắt theo `opt/nekko_nohv`: chặt hơn, mặc định kernel chạy trần.
- Ngoại lệ #DF không bị bắt riêng (triple fault vẫn có dump); chỉ #PF user-mode và #GP bị lọc. MSR liên quan VMX không bị chặn (CPUID đã giấu VMX).
- Hypercall 3 `ProtectRange` (H4) chờ R2 (`mm_space`): cần biết đâu là mã/bảng trang của kernel.
- Chỉ xAPIC và Intel VT-x (không SVM, không x2APIC; lõi x2APIC ⇒ chỉ ảo hoá lõi khởi động). UART COM2 cố định (máy thật cần cổng khác: H5).
- Một lõi phụ không vào được VMX thì dừng trong HV và kernel không khởi động được nó (SMP thiếu lõi).

### 12.3 Rà soát đợt hai

- `Hv_HostFault` cũ mù vector và lệch stack: nay mỗi vector có đoạn 16 byte riêng (`Hv_HostStubs + vec*16`) đẩy mã lỗi giả (nếu CPU không đẩy) và số vector; `Hv_HostCommon` căn stack 16 trước khi gọi `Hv_HostException(vec, err, rip, cs, rflags, rsp)`. Kiểm bằng lệnh COM2 `hostfault` (ud2 trong host ⇒ vector 6 + RIP thật).
- `Hv_Vmread`/`Hv_Invept` nay kiểm CF/ZF; thất bại ⇒ `Hv_VmFailed` in và dừng (không chạy tiếp với rác / TLB EPT cũ).
- Trampoline + hộp thư (chứa CR3 và stack của HV) được xoá ngay khi mọi lõi phụ đã đi; ranh giới 4 KiB của EPT ẩn đã được `hv_ept_test` kiểm (trang kề cận giữ nguyên quyền).
- Nhánh không có HV: `HvGuest_Init` kiểm bit hypervisor rồi chữ ký `NekkoHV` trước khi dùng `VMCALL`; chưa kiểm được thì `kstate_DebugHook` giữ nil và không gọi gì (smoke không HV, và HV.EXE hỏng đều đã thử).
- `fxsave` ở đường exit: đủ cho x87/SSE vì mã HV không dùng AVX (lệnh SSE kiểu cũ giữ nguyên nửa trên của YMM). Nếu sau này bật AVX trong HV thì phải đổi sang `xsave`.
- Test mới (`hv_debug_test.py`, app `hvtest.exe`): COM2 bị giấu (đọc 0xFF; không bật debug thì không giấu), guest đọc vùng HV bị chặn + báo + tiêm #GP + máy sống, #PF Ring 3 có dump đầy đủ, lỗi trong HV ra đúng vector.
