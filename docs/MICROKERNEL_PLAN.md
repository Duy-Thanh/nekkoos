# Kế hoạch đại tu: microkernel thật và bỏ PE

Trạng thái: **G0 đến G4, G5.1 (shell ra Ring 3), G5.2 (sudo/mật khẩu ra `auth_app`) G5.3 (kernel không còn driver FAT16/ATA) và G5.4 (bàn phím, chuột, PCI, power ra Ring 3) đã xong** (2026-12-17, x86_64; ARM64 chưa build lại). `date` ra `CLOCK.EXE`, test chuột đã có. **G5.5 (console ra `CONSOLE.EXE`) đã xong**; G5.6 chưa làm. Nợ ARM64 (G6): `boot_arm64.pas` còn gọi `Fat16K_*`, cần server bàn phím UART và power; `Hal_PrintWallClock` còn ở bản ARM64; ARM64 chưa có console server và `app_api` ARM64 chưa có `App_ConsoleAttach`; `RTC_GetSeconds` chỉ trả trường giây (ảnh hưởng syscall 96).
Cả ba quyết định ở §5 đã được chấp thuận: ELF, capability, ARM64 được phép lệch.
§1 mô tả hiện trạng **trước** G0/G1/G2.

## 1. Hiện trạng

`Kernel.exe` link khoảng 21.700 dòng Pascal (chưa kể NASM).

| Nhóm nằm trong kernel | Unit | Dòng |
|---|---|---|
| Link vào nhưng không unit nào dùng | `fat16fs`, `ata_hw` | ~3.500 |
| Filesystem và đĩa | `fat16_kernel`, `ata_kernel`, `fat16` | ~1.800 |
| Chính sách: shell, sudo, mật khẩu, SHA-256 | `internal_shell`, `sudo_dispatch`, `passwd_parser`, `kerncrypto` | ~1.300 |
| Driver | `power`, `pci`, `input_drv`, `rtc` | ~900 |
| Nạp chương trình | `pe_loader`, `elf_loader`, `program_loader` | ~800 |

Ngoài ra `context`, `isr`, `interrupt_impl`, `mmu_impl`, `platform_impl` có vẻ cũng không ai `uses`.
Phải xác nhận bằng cách bỏ khỏi link trước khi xoá.

### 1.1 Lỗi cô lập (nặng hơn chuyện code lẫn lộn)

| # | Vấn đề | Chỗ |
|---|---|---|
| S1 | Chỉ có một IOPB dùng chung, không đổi theo tiến trình: cổng I/O đã cấp cho một daemon thì **mọi** tiến trình Ring-3 dùng được | `gdt.pas` `Gdt_GrantPortAccess` |
| S2 | Ảnh app, stack, heap, trang vDSO đều RW và không có NX: không có W^X | `pe_loader.pas:477-490` |
| S3 | `UserPtrOk` chỉ kiểm một địa chỉ đầu, không kiểm cả vùng kernel sẽ ghi (24 byte ở syscall 8, 55 byte ở syscall 10) | `syscall_dispatch.pas` |
| S4 | Quyền dựa trên `UID = 0` và cờ jail/phantom nằm rải trong dispatcher và scheduler, không phải quyền theo từng tài nguyên | `syscall_dispatch.pas` |
| S5 | IPC gửi được tới bất kỳ thread nào còn sống; việc chặn là các ngoại lệ viết tay (ATA, loại message đặc quyền) | syscall 5 |

S1 đến S3 là kết luận từ đọc code, chưa viết chương trình khai thác để kiểm chứng.

### 1.2 Di sản PE/bflat

- Kernel là PE DLL export `KernelMain`; app là PE export `AppMain`, loader tra tên trong export table.
- App tìm kernel qua vDSO: loader quét **từng byte** tìm `0x1337BEEFCAFE8BAD` rồi vá.
- vDSO là mã máy được kernel phát ra từng byte, gắn với ABI Win64 (đối số ở RCX, vài syscall ở RBX).
- Phải xoá relocation type-0 trong COFF sau mỗi lần compile.
- ARM64 đã dùng ELF và `svc` trực tiếp, nên hiện có hai bộ toolchain, hai loader, hai `app_api`.

### 1.3 Kết quả G0/G1

`test/automation/isolation_test.py` tái hiện S1-S3 và hai lỗ phát hiện khi làm, tất cả đều rớt trước khi sửa:

- **S6:** mọi tiến trình do root tạo chạy với IOPL=3 (mọi cổng, kể cả `cli`).
- **S7:** guard page được map thành trang đọc được, trỏ vào vật lý 0.

S3 nặng hơn dự đoán: một buffer tràn khỏi vùng map làm reboot máy. IOPL=3 cũng che lỗi `ata_app`
đọc cổng trước khi xin quyền.

Đã xoá `fat16fs`, `ata_hw`, `context`, `isr`, `mmu_impl` (~3.900 dòng). `interrupt_impl`,
`platform_impl`, `timer_impl` vẫn được tham chiếu qua symbol `HAL_*`.

Còn lại của cô lập: S4, S5 (chờ capability ở G4); ARM64 chưa kiểm quyền ghi và trang dữ liệu
user vẫn thực thi được.

## 2. Đích đến

Kernel chỉ giữ: không gian địa chỉ và bộ nhớ vật lý, thread và lập lịch, IPC, ngắt/ngoại lệ/timer,
quyền truy cập tài nguyên (cổng, MMIO, IRQ, DMA), và nạp các server đầu tiên.

```
Ring 3:  init | auth | vfs/fat16 | ata | console | input | power/acpi | shell, app
         ------------------------------ IPC ------------------------------
Ring 0:  mm | sched | ipc | irq/timer | capability          + arch/<arch>
```

### 2.1 Định dạng và ABI

| Phương án | Được | Mất |
|---|---|---|
| **A. ELF64 cho kernel và app (đề xuất)** | Một toolchain và một loader với ARM64; bỏ vá relocation; có quyền R/W/X theo segment | Đổi ABI từ Win64 sang SysV: phải sửa các hàm trong `Hardware.asm` và inline asm |
| B. Vẫn compile COFF, chuyển sang định dạng phẳng tự đặt | Giữ ABI | Thêm một công cụ và một định dạng tự bảo trì |
| C. Giữ PE, chỉ dọn loader | Ít việc nhất | Hai kiến trúc tiếp tục lệch nhau |

Bootloader vẫn là PE vì UEFI bắt buộc. Với phương án A, nó nạp kernel ELF và chuyển đối số sang SysV tại
đúng một điểm.

## 3. Lộ trình

Mỗi giai đoạn kết thúc ở trạng thái boot được, `make test` và `verify_pascal_link.sh` qua.

**G0. Dọn và dựng lưới an toàn**
- Xoá unit chết sau khi xác nhận bằng link.
- Thêm test âm cho S1, S2, S3 (chúng phải rớt trước khi sửa).
- Thêm kiểm tra phụ thuộc: unit lõi không được `uses` FS, shell, sudo, driver.

**G1. Vá cô lập** (độc lập với việc tách)
- IOPB theo tiến trình, nạp khi chuyển thread trên từng lõi.
- NX và W^X cho app.
- Một hàm duy nhất kiểm tra cả vùng nhớ user (địa chỉ, độ dài, ghi được hay không).

**G2. ABI syscall không phụ thuộc định dạng**
- `app_api` x86 gọi `int 0x80` trực tiếp như bản ARM64, port I/O là inline asm.
- Thống nhất thanh ghi đối số, bỏ các ngoại lệ RBX.
- Bỏ vDSO và việc quét/vá magic.

**G3. Chuyển sang ELF**
- App trước (đã có `elf_loader`; thêm quyền theo segment), sau đó kernel và bootloader.
- Đổi `Hardware.asm` sang SysV. Xoá `pe_loader` và `strip_coff_relocs.py`.

Kết quả G3a (app): mọi app là ELF64 tĩnh, link bằng `ld.lld` với `src/user/x86_64/crt0.asm`; `pe_loader` đã xoá.
G3b (kernel): `Kernel.exe` là ELF64 static-PIE (SysV, `-Cg`, `ld.lld -pie`); `Hardware.asm` đã sang SysV; bootloader
(vẫn PE/UEFI) nạp PT_LOAD, áp reloc `R_X86_64_RELATIVE` (giữ KASLR) và gọi `KernelMain` qua thunk `CallKernel`
(Win64 → SysV). `strip_coff_relocs.py` còn giữ vì chỉ `boot.o` còn là COFF. Lộ ra khi làm G3a, **chưa sửa**: `cd ..` từ thư mục con không lên được thư mục cha
(có từ trước G3).

**G4. Cơ chế mà server cần**
- IPC đồng bộ call/reply, người gửi do kernel xác nhận, chia sẻ bộ nhớ qua cấp quyền.
- Capability (handle) cho endpoint, cổng, MMIO, IRQ, DMA, thay cho `UID = 0`.
- Bootloader nạp một **boot bundle** (các server đầu) để kernel không cần đọc FAT16 lúc boot.

Kết quả G4a: `caps.pas` định nghĩa 11 quyền; mỗi thread có `Caps`; mọi kiểm tra `isKing`/`UID = 0` trong syscall và
"là daemon FAT16" (gửi ATA) đã thành kiểm quyền; ACPI/ATA/FAT16/Mouse chỉ nhận quyền cần thiết; syscall 104 bỏ quyền.
Kết quả G4b: syscall 105-107. `IpcCall` đi qua đúng các kiểm tra của `Send` (hàm `SendChecked`), ghi trạng thái chờ vào thread
**trước** khi gửi nên câu trả lời không thể đến sớm hơn; `IpcReply` chỉ được chấp nhận từ thread mà lời gọi nhắm tới
(kernel ghi `WaitingOn`), nên không thể giả mạo; quá 5 s thì tự bỏ. Test: `isolation_test.py` với `rpctest.exe`.
Kết quả G4c: bootloader đọc `BUNDLE.BIN` (ACPI, ATA, FAT16, MOUSE, SYSLOGON) vào RAM và đưa địa chỉ qua `BootInfo`
(offset 64, 72). SHA-256 của bundle được `scripts/make_bundle.py` nhúng vào `Kernel.exe` **trước khi ký**; `boot_bundle.pas`
tính lại và dừng boot nếu lệch, nên chuỗi tin cậy là: chữ ký RSA → kernel → băm → bundle. `SpawnDaemon` và SYSLOGON
lấy từ bundle (thiếu bundle thì rơi về đọc FAT16 như cũ). Test: `bundle_test.py` (bundle sạch boot được, sửa 1 byte thì từ chối).
Chưa làm: kernel vẫn còn driver FAT16/ATA riêng (đọc `run`, `cat`, logout...), bỏ ở G5.3; handle cho endpoint/IRQ (vẫn địa chỉ bằng thread id), boot bundle. S4/S5 của §1 vẫn mở.

**G5. Đưa dịch vụ ra Ring 3**, theo thứ tự ít phụ thuộc trước:
1. Shell builtin trong kernel (syscall 88) chuyển vào `shell_app`.
2. Sudo, mật khẩu, SHA-256 thành server `auth` (syscall 94).
3. `fat16_kernel` và `ata_kernel` biến mất: kernel khởi động từ boot bundle, chỉ còn daemon.
4. Bàn phím, chuột, PCI, power thành server nhận IRQ qua IPC.
5. Console: server giữ framebuffer; kernel chỉ giữ serial cho log và panic.
6. Bỏ jail/phantom khỏi kernel (không có capability thì không làm được).

Kết quả G5.1: syscall 88 (kernel tự phân tích chuỗi lệnh) đã bị xoá cùng `internal_shell.pas`. Shell Ring-3 tự xử lý
`clear/help/uname/mem/uptime/pci/date/run/daemon/logout/shutdown/reboot`; kernel chỉ còn bốn lời gọi có kiểu 108-111
(`proc_syscalls.pas`). Login và explorer dùng `App_Spawn`. Tạm giữ trong kernel: quét PCI/đọc đồng hồ (chờ G5.4),
việc nạp chương trình từ đĩa (chờ G5.3), tắt/khởi động lại (`power.pas`, chờ G5.4). Test mới: `logout` trong `extra_test.py`.

**G6. Đồng bộ ARM64**
- Đưa bản ARM64 về cùng ABI, cùng server, cùng boot bundle.

## 4. Rủi ro

- **G3 là bước lớn nhất:** sai ABI trong asm thường thành triple fault không log. Chuyển theo từng nhóm hàm.
- **G5.3:** sudo, boot và shell đều đang đọc file qua kernel, nên phải xong G4 và G5.1, G5.2 trước.
- **Race SMP:** tách server làm đổi timing; các lỗi kiểu handshake chuột có thể lộ lại.
- **ARM64** sẽ lệch trong G2 đến G5. Đề xuất chấp nhận và bắt kịp ở G6.

## 5. Cần quyết định trước khi làm

1. Định dạng: A, B hay C? (đề xuất A)
2. Quyền: capability như G4, hay giữ UID trong kernel và chỉ dời code ra ngoài? (đề xuất capability)
3. Trong lúc đại tu có cần giữ ARM64 chạy được ở từng bước không? (đề xuất không)
