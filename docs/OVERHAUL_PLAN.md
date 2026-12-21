# Kế hoạch viết lại lõi kernel (R-series)

Tiếp nối [MICROKERNEL_PLAN.md](MICROKERNEL_PLAN.md). Kế hoạch cũ (G0–G5) đưa **dịch vụ** ra Ring 3. Kế hoạch này **viết lại từ đầu**
các thành phần còn ở Ring 0, từng thành phần một, theo thiết kế sạch có bất biến, mô hình đồng thời và ranh giới kiến trúc được định nghĩa trước khi viết mã.
Mã cũ không được vá để "đỡ hơn": nó bị thay thế rồi xoá.

Mục tiêu theo thứ tự ưu tiên:

1. **An toàn**: TCB nhỏ, mọi quyền tường minh, mọi tham số từ user bị kiểm tra ở một chỗ.
2. **Cứng cáp**: bất biến viết thành mã và kiểm được; lỗi bắt tại nơi gây ra; hết tài nguyên là lỗi báo được, không phải chết kernel.
3. **Đa kiến trúc ngay từ thiết kế**: x86_64, ARM64, RISC-V dùng chung lõi; mỗi thành phần có hợp đồng với `arch/` định nghĩa trước khi viết.

Trạng thái: bản nháp. R1 xong; đặc tả R2 ở [design/mm_space.md](design/mm_space.md) (chờ chốt câu hỏi §11).

---

## 1. Vì sao viết lại (hiện trạng)

Số dòng là của 2026-12-18; mục (!) là lỗi hoặc mối nguy đã thấy tận mắt.

| Thành phần | Hiện trạng | Vì sao không vá được |
|---|---|---|
| Scheduler `scheduler.pas` 1765 dòng + `scheduler_dispatch.pas` | Mảng thread phẳng, process = thread, một khoá toàn cục, đọc trường qua **offset byte hằng số**, dọn zombie nhả khoá giữa `SwitchTask`. (!) Ngữ cảnh shell từng chạy dưới thread ATA, chưa rõ nguyên nhân | Lỗi nằm ở **cấu trúc** (không có máy trạng thái, không có thứ tự khoá, nhiều đường sửa cùng một trường); vá từng chỗ không loại được cả lớp lỗi |
| Trap / chuyển ngữ cảnh (`Hardware.asm`, `interrupt_handlers.pas`, `syscall_dispatch` phần RSP) | Khung ngắt, quy ước RSP trả về, syscall đổi thread bằng cách trả RSP | Hợp đồng "trả RSP hợp lệ" từng gây reboot 2 lần; đây là điểm nguy hiểm nhất nên phải thiết kế lại cùng scheduler |
| PMM `pmm.pas`, VMM `vmm.pas` | Bitmap + đếm 1 byte; bảng trang không có vùng (VMA); chỉ flush TLB cục bộ | Kernel không biết ai sở hữu trang nào, không có hạn mức, không có shootdown, W^X nằm rải rác |
| Kernel heap `heap.pas` | Một khối first-fit | Phân mảnh, không bắt được tràn / dùng sau free |
| Địa chỉ đối tượng + IPC | Gọi nhau bằng id ô thread (+serial), `GetPIDByName`, "người gửi giả" cho IRQ, hộp thư theo thread | Id bị tái dùng; không có handle nên không uỷ quyền/thu hồi được |
| Lớp syscall `syscall_dispatch.pas` 653 dòng | Một `case` lớn, mỗi nhánh tự kiểm tham số và quyền, còn jail/phantom | Khó kiểm toán; thêm syscall dễ sót kiểm tra |
| Khởi tạo `kernel_main.pas` | Kernel tự sinh, tự chờ handshake, tự respawn từng server | Chính sách dịch vụ nằm trong kernel |
| HAL / `arch/` | Hợp đồng có nhưng lệch giữa x86 và ARM64; x86 legacy chen vào lõi | ARM64 không build lại được; RISC-V chưa có |

---

## 2. Cách viết lại (áp dụng cho **mọi** thành phần)

Mỗi thành phần đi qua cùng sáu bước. Không bước nào bỏ qua được.

1. **Đặc tả** (`docs/design/<tên>.md`, ngắn): trách nhiệm, cái nó **không** làm, cấu trúc dữ liệu, **bất biến**, API, mô hình đồng thời (khoá nào, thứ tự khoá, cái nào chạy trong ngắt),
   các kiểu lỗi và cách báo, hợp đồng với `arch/`. Bạn duyệt đặc tả trước khi viết mã.
2. **Tách lõi thuần khỏi phần cứng.** Logic (cấp khung, chọn thread, bảng handle, hàng đợi IPC) viết thành unit **không gọi trực tiếp phần cứng**, chỉ qua một HAL nhỏ khai báo sẵn.
   Nhờ vậy chạy được trong tiến trình Linux với HAL giả (host test).
3. **Test trước**: host test cho bất biến và các ca biên (hết bộ nhớ, đua giả lập, hủy giữa chừng); test QEMU cho tích hợp. Có `CheckInvariants` chạy được khi bật `*_DEBUG`.
4. **Viết mã mới** thành unit mới, tên mới (không sửa đè unit cũ). Mã cũ vẫn chạy.
5. **Chuyển đổi** ở đúng một ranh giới: unit cũ trở thành lớp mỏng gọi sang unit mới, từng nơi gọi được đổi dần; khi không còn nơi gọi nào thì **xoá hẳn** unit cũ.
   Hệ thống boot được và `make test` qua ở mỗi bước chuyển.
6. **Soak**: chạy vòng stress dài (nhiều lần boot, tải đồng thời) với `*_DEBUG` bật; chỉ khi sạch mới sang thành phần kế.

Quy tắc kèm theo:

- **Đi từ dưới lên**: thành phần dưới xong và ổn định rồi mới viết thành phần dùng nó.
- **Một thành phần một nhánh**, một thay đổi hợp đồng mỗi lần. Hoàn nguyên được từng thành phần.
- **Không `Sleep`/vòng thử lại để che lỗi.** Thấy lỗi ngẫu nhiên thì thêm công cụ bắt (như `StackAlarm`), không thêm chờ.
- **Lõi không biết kiến trúc:** chỉ `uses` các hợp đồng HAL; lint phụ thuộc trong `verify_pascal_link.sh` mở rộng dần.
- **Quyền tường minh:** không kiểm `UID = 0` ở đâu; UID chỉ cho quyền file.

---

## 3. Các thành phần, theo thứ tự viết

Kích cỡ: S (vài giờ), M (vài buổi), L (nhiều buổi, có bước con). "Cần" là thành phần phải xong trước.

### R1. Bộ cấp khung vật lý `mm_frame` *(L, cần: không)*

Thay `pmm.pas`.

- **Mô hình:** mỗi khung RAM có một bản ghi (đếm tham chiếu 16 bit có kiểm tràn/âm, loại sử dụng, chủ sở hữu = process + serial, cờ). Khung phần cứng/firmware/kernel là "reserved" tường minh, không phải suy ra từ đếm = 0.
- **Cấp phát:** buddy theo bậc (1…1024 trang) cho khối liên tục; danh sách trống theo lõi cho trang đơn; vùng DMA (dưới 4 GiB) tách riêng.
- **Đồng thời:** khoá theo vùng buddy + khoá riêng cho cache lõi; thứ tự khoá ghi trong đặc tả; không giữ khoá khi tô/zero khung.
- **Chống lỗi:** mọi `Free` kiểm khung đang được cấp và đúng chủ; double free và free khung reserved báo và **không** làm hỏng trạng thái; chế độ debug tô mẫu và kiểm khi cấp lại.
- **Kế toán:** tổng khung cấp cho từng process, đọc được cho hạn mức (R2).
- **Lõi thuần:** nhận bản đồ bộ nhớ và vùng siêu dữ liệu từ HAL; host test chạy trên mảng RAM giả.

Hoàn tất khi: host test (cấp/free ngẫu nhiên hàng triệu bước, mọi bất biến giữ), `pmm.pas` xoá, vòng stress không rò khung.

### R2. Quản lý không gian địa chỉ `mm_space` *(L, cần: R1)*

Thay `vmm.pas` + phần page-walk trong `arch_hal`.

- **Mô hình:** một `Space` = gốc bảng trang của kiến trúc (mờ) + danh sách vùng (VMA: `[đầu, cuối, quyền, loại, chủ sở hữu khung]`). Mọi map/unmap/đổi quyền đi qua `Space`, không ai ghi bảng trang trực tiếp.
- **W^X và NX ở một chỗ:** quyền suy ra từ loại vùng; không có đường tạo trang vừa ghi vừa thực thi.
- **Truy cập bộ nhớ user:** `CopyFromUser`/`CopyToUser`/`UserStringLen` dựa trên VMA (và bắt page fault trong lúc sao chép), thay `IsUserRange` đi dò bảng trang.
- **TLB shootdown đúng:** `Space` theo dõi lõi nào đang chạy nó; gỡ map/đổi quyền gửi IPI tới lõi đó và chờ xác nhận (HAL cung cấp `Hal_TlbShootdown`).
- **Hạn mức:** mỗi `Space` có trần số khung; vượt là lỗi `ENOMEM` báo được, không phải panic.
- **Vòng đời:** huỷ `Space` giải phóng đúng những gì nó sở hữu (theo đếm tham chiếu của R1); khung chia sẻ thì chỉ bớt một chủ.
- Cơ sở cho bộ nhớ theo nhu cầu (demand paging) sau này mà không đổi hợp đồng.

Hoàn tất khi: `AllocMem/FreeMem/MapPhys/AllocDma/CreateSharedBuffer` và loader ELF đều dùng `Space`; không còn chỗ nào ngoài `mm_space` ghi bảng trang; `vmm.pas` xoá.

### R3. Heap kernel `kheap` *(M, cần: R1)*

Thay `heap.pas`.

- Slab cho đối tượng kích cỡ cố định (handle, message, VMA, bản ghi tiến trình); khối lớn xin thẳng buddy.
- Redzone hai đầu và tô mẫu khi `KHEAP_DEBUG`; bắt tràn và dùng sau free.
- Hết bộ nhớ trả `nil` tường minh; mọi nơi gọi phải xử lý (lint: cấm dùng kết quả chưa kiểm).

### R4. Lớp trap và ngữ cảnh *(L, cần: R1; thiết kế chung với R5)*

Viết lại phần asm vào/ra kernel và quy ước chuyển ngữ cảnh. **Đây là thành phần nguy hiểm nhất**, nên viết cùng R5 và có đặc tả riêng.

- **Khung ngắt có bố cục khai báo một nơi** (sinh hằng số dùng chung cho asm và Pascal, không còn số 11, 12, 13… viết tay).
- **Chuyển ngữ cảnh tách khỏi syscall:** syscall không bao giờ trả RSP. Syscall chỉ trả giá trị; nếu cần đổi thread thì đặt cờ `NeedResched` và đường quay về xử lý. Quy tắc §2.3 AGENTS.md trở thành **không thể vi phạm** vì kiểu hàm không cho phép.
- Kernel stack nằm trong vùng ảo riêng, **có guard page**, mỗi thread một stack; ngắt quan trọng (NMI, double fault) có stack riêng (IST/tương đương).
- Điểm vào thống nhất cho ba kiến trúc: ngoại lệ, ngắt, syscall đều gọi vào cùng bộ xử lý Pascal với một cấu trúc khung trừu tượng.

### R5. Thread, process và scheduler `sched` *(L, cần: R2, R3, R4)*

Thay `scheduler.pas`, `scheduler_dispatch.pas`, `ipc.pas` (phần chặn/đánh thức).

- **Process và Thread tách riêng.** Process: `Space`, bảng handle (R6), quyền, hạn mức, serial. Thread: ngữ cảnh, stack, trạng thái. Bắt đầu với một thread mỗi process nhưng cấu trúc không cản đa luồng.
- **Máy trạng thái tường minh** `Created → Ready → Running → Blocked(lý do) → Exiting → Dead`; **mọi** chuyển trạng thái đi qua một hàm duy nhất kiểm chuyển hợp lệ. Không còn số `Active = 0..4` rải rác.
- **Một nguyên thủy chặn duy nhất: `WaitQueue`** (có thời hạn). Sleep, IPC call, chờ notification, chờ I/O đều xây trên nó. Mất đánh thức và đánh thức hai lần bị loại bởi thiết kế (đánh dấu "sắp chặn" trước khi nhả khoá).
- **Hàng đợi sẵn sàng theo lõi**; khoá theo hàng đợi; thứ tự khoá ghi trong đặc tả. Cân bằng tải đơn giản (đẩy khi lõi rảnh).
- **Reaper:** tài nguyên của thread/process đã chết (stack, `Space`) chỉ được giải phóng **sau khi** không lõi nào còn chạy trên đó; không còn nhả khoá giữa chuyển ngữ cảnh.
- **Bộ hẹn giờ** (timer wheel) thay vòng quét `WakeUpTick`.
- `Sched_CheckInvariants` (mỗi lõi đúng một thread hiện tại; mỗi stack đúng một chủ; `Running` ⇔ có lõi; không zombie đang chạy) chạy ở mỗi lần chuyển khi `SCHED_DEBUG`.

Hoàn tất khi: lỗi ngữ cảnh ngẫu nhiên không còn (100 boot + stress sạch với kiểm tra bất biến bật); `scheduler.pas`, `scheduler_dispatch.pas` xoá.

### R6. Handle, capability và IPC `cap` / `ipc` *(L, cần: R5)*

Thay `caps.pas`, `ipc_kernel.pas` và việc gọi nhau bằng thread id.

- **Bảng handle theo process**; mỗi handle = (đối tượng, quyền). Đối tượng có đếm tham chiếu: `Endpoint`, `Notification`, `Irq`, `MmioRegion`, `PortRange`, `DmaBuffer`, `ThreadControl`, `MemoryObject`.
- **Endpoint** tách khỏi thread. Server tạo endpoint, client giữ handle gửi. Hết `GetPIDByName` và địa chỉ bằng id ô thread.
- **Notification** (cờ bit, không chặn, không mất) cho IRQ và sự kiện; hết "người gửi giả" `IRQ_SENDER_*`.
- **Call/Reply** với **reply handle dùng một lần** do kernel cấp lúc nhận call: không thể giả mạo, không thể trả lời hai lần.
- **Truyền và thu hồi handle** trong message: chỉ truyền được quyền mình có (không bao giờ nhiều hơn); thu hồi theo cây dẫn xuất.
- **Hộp thư theo endpoint**, kích thước cố định, chính sách khi đầy rõ ràng (call chặn có thời hạn; notification gộp bit).
- Quyền ban đầu của tiến trình lấy từ **manifest** trong bundle (R8), không còn mặt nạ `Caps` truyền tay.

### R7. Lớp syscall *(M, cần: R6)*

Thay `syscall_dispatch.pas`, `syscall_core.pas`, `syscall_impl.pas`.

- **Bảng khai báo** `{số, tên, kiểu từng đối số, quyền/handle cần}`; một bộ giải mã chung kiểm số đối số, kiểu, và đưa con trỏ user qua `CopyFromUser/ToUser`. Thêm syscall = thêm một dòng bảng + một hàm có kiểu rõ ràng.
- **Một mô hình lỗi** (mã lỗi âm có tên) cho mọi syscall; `app_api` dịch ở một chỗ.
- Đánh số lại theo nhóm; có syscall `Version`. Bảng ánh xạ cũ→mới trong lúc chuyển.
- Thread vi phạm bị kết thúc qua **một** đường (hết jail/phantom, G5.6).

### R8. Khởi tạo và dịch vụ *(M, cần: R6)*

- `INIT.EXE` là tiến trình duy nhất kernel sinh từ bundle; nó đọc manifest dịch vụ (ảnh, quyền, phụ thuộc, chính sách khởi động lại) và sinh phần còn lại.
- Chuyển ra khỏi kernel: chờ handshake, respawn chuột, giết/sinh lại khi quá hạn, `kstate_*DaemonId`. Kernel không còn biết "ATA", "FAT16", "KBD".
- **Name server** (Ring 3): dịch vụ đăng ký endpoint theo tên, client xin handle. Manifest ký cùng bundle; `bundle_test` mở rộng kiểm.

### R9. Lớp kiến trúc và hợp đồng HAL *(L, chạy xuyên suốt, hoàn tất sau R7)*

- Hợp đồng HAL là **tài liệu + kiểm tra tự động**: mỗi kiến trúc phải cung cấp đủ danh sách hàm đã đặc tả (R1–R8 mỗi cái thêm phần của mình); thiếu hàm là build lỗi.
- **x86_64:** đưa `input_drv`, `pci`, `rtc` legacy ra khỏi lõi vào `arch/x86_64`; viết lại trap asm theo R4.
- **ARM64:** cài `ppca64`; port từng thành phần sau khi nó ổn định trên x86 (không port bản đang đổi); server bàn phím UART/power (PSCI)/console cho ARM64; test QEMU virt vào `make test`.
- **RISC-V 64:** PLIC+CLINT, Sv39, SBI; chạy cùng bộ test. Chỗ nào lõi còn giả định x86 sẽ lộ ra: **sửa lõi, không thêm `if arch`.**
- **Host test** của lõi thuần (R1, R5 phần chính sách, R6 bảng handle) là cổng bắt buộc cho cả ba kiến trúc.

### R10. Củng cố cuối *(M, cần: tất cả)*

Fuzz syscall (tham số/con trỏ ngẫu nhiên: kernel không panic, tiến trình sai bị kết thúc sạch); đo TCB (số dòng Ring 0, số điểm vào) và đặt ngân sách có lint; chế độ release; nhật ký sự cố trong RAM in ra khi panic; cập nhật tài liệu cũ (README, ARCHITECTURE còn mô tả C#).

---

## 3b. Track H: hypervisor mỏng làm kính lúp (chen ngang theo yêu cầu 2026-12-18)

**Ý tưởng:** một hypervisor rất nhỏ nạp trước kernel khi phần cứng hỗ trợ ảo hoá; kernel chạy làm guest của nó. Phần cứng không hỗ trợ thì kernel chạy trần như hiện nay (không phụ thuộc HV). Chạy trong QEMU (nested KVM, máy này có VT-x và `nested=Y`) rồi sau này trên máy thật. QEMU cho thấy phần cứng đang làm gì, HV cho thấy bên trong kernel từ phía dưới.

**Giá trị:** (1) gỡ lỗi: bắt ghi vào ô `Rsp` của thread/bảng trang bằng EPT, ghi vết ngắt/lỗi/chuyển ngữ cảnh ngoài kernel nên không đổi timing của kernel; (2) bảo mật: bảo vệ bộ nhớ mã/bảng trang kernel bằng EPT chỉ-đọc, kiểm chứng; (3) tương tác: kênh điều khiển/quan sát từ ngoài.
**Ràng buộc:** nhỏ và kiểm chứng được (bề mặt tấn công mới); không bao giờ là điều kiện để kernel chạy; HV và kernel không dùng chung mã trạng thái.

| Bước | Nội dung | Cần |
|---|---|---|
| H0 | Công cụ QEMU: `rr` record/replay, gdbstub + watchpoint lên `Rsp`, `-d int,cpu_reset`, soak giữ lại trạng thái khi bắt lỗi | không (làm ngay) |
| H1 | Đặc tả HV: mô hình guest, VM-exit tối thiểu, EPT, giao diện quan sát, nạp từ bootloader | H0 |
| H2 | HV x86 tối thiểu (VT-x): chạy kernel làm guest, passthrough, ghi vết VM-exit | H1 |
| H3 | Watchpoint EPT + kênh debug (đọc bộ nhớ guest, dừng-và-dump) | H2 |
| H4 | Bảo vệ (EPT chỉ-đọc cho mã/bảng trang kernel) | H3 + R2 |
| H5 | ARM64 EL2 / RISC-V H | R9 |

H0 làm trước và độc lập với R-series. H1–H3 chen vào lúc nào không chặn R2; đặc tả R5 cần kết quả H0/H3 để giải lỗi ngữ cảnh 1/50 (xem AGENTS.md §15.5).

## 4. Thứ tự và cổng

```
R1 mm_frame ─► R2 mm_space ─► R3 kheap ─┐
                    │                    ├─► R5 sched ─► R6 cap/ipc ─► R7 syscall ─► R8 init
              R4 trap/context ───────────┘
R9 (HAL, ARM64, RISC-V) chạy sau mỗi thành phần ổn định ──► R10
```

| Cổng | Điều kiện sang bước sau |
|---|---|
| R1 → R2 | Host test sạch; `pmm.pas` đã xoá; stress không rò khung |
| R2 → R5 | Không chỗ nào ngoài `mm_space` ghi bảng trang; `CopyFromUser` là đường duy nhất vào bộ nhớ user |
| R4+R5 → R6 | Lỗi ngữ cảnh ngẫu nhiên hết (100 boot + stress sạch, invariant bật); thread cũ xoá |
| R6 → R7 | Không còn địa chỉ bằng thread id trong `app_api` |
| R7 → R9 (ARM64/RISC-V) | ABI và manifest ổn định; đổi ABI sau đó phải sửa ba kiến trúc |

Cổng chưa qua thì không sang bước sau.

## 5. Rủi ro

| Rủi ro | Giảm bằng |
|---|---|
| Viết lại đồng thời làm hệ thống không boot được hàng tuần | Mỗi thành phần viết cạnh bản cũ, đổi ở một ranh giới; `make test` qua ở mỗi bước chuyển; một thành phần một nhánh |
| Lỗi ngữ cảnh hiện tại không được hiểu, bản mới lặp lại nó | Đặc tả R4/R5 phải **giải thích** lỗi đã thấy (hoặc chứng minh bản mới không thể mắc); `StackAlarm` giữ nguyên cho đến khi R5 thay |
| Thiết kế sai từ đặc tả | Bạn duyệt đặc tả trước khi viết mã; host test bắt lỗi logic sớm |
| Đổi ABI làm gãy hàng loạt app | Bảng ánh xạ cũ→mới; chuyển từng syscall; `isolation_test` giữ nguyên ý nghĩa |
| ARM64/RISC-V lệch tiếp | Chỉ port thành phần đã ổn định; hợp đồng HAL kiểm tự động |
| Quá khối lượng, bỏ dở | Mỗi thành phần tự đủ và commit được; có thể dừng sau bất kỳ thành phần nào, hệ thống vẫn tốt hơn trước |

## 6. Việc giữ lại từ kế hoạch cũ

- G5.6 (bỏ jail/phantom) → R7. G6 (ARM64) → R9. "Handle cho endpoint/IRQ" → R6.
- Giữ nguyên: định dạng ELF, chuỗi tin cậy bundle (chữ ký → kernel → băm → bundle), mô hình server Ring 3 đã làm ở G5.
