# CLAUDE.md

Hướng dẫn cho Claude Code khi làm việc trong repo này. Quy tắc cứng, kiến trúc, syscall ABI và các bẫy
đã biết nằm trong AGENTS.md (nạp bên dưới). File này chỉ bổ sung những gì AGENTS.md chưa nói hoặc đã cũ.

@AGENTS.md

Đang đại tu kiến trúc theo [docs/MICROKERNEL_PLAN.md](docs/MICROKERNEL_PLAN.md): đọc trước khi thêm gì vào kernel.

---

## Lệnh

```bash
./build.sh                  # x86_64: compile, link, ký kernel, tạo hdd.img
./verify_pascal_link.sh     # sau build: không .cs, không RTTI, đủ entry point
./run.sh                    # QEMU + KVM, serial ra stdio
make test                   # smoke + extra + hwcheck + isolation (cần hdd.img đã build)
python3 test/automation/smoke_test.py          # chạy riêng một bộ test (không chọn được từng bước)

./build_arm64.sh            # build/arm64/kernel.bin + disk.img
./run_arm64.sh              # QEMU virt, thoát bằng Ctrl-A X
python3 test/automation/arm64_boot_test.py
python3 test/automation/arm64_extra_test.py
```

- `build.sh` chạy `pkill -f qemu-system-x86_64`: **mọi** QEMU x86 đang mở sẽ bị tắt, kể cả VM của người dùng.
  Kiểm tra trước khi build.
- `build.sh` chèn public key của `private.pem` (gitignored) vào `src/boot/boot.pas`. Máy có khoá khác sẽ làm
  file này đổi sau build: đừng commit thay đổi đó cùng việc khác.
- Test đăng nhập bằng `root` / `nekko123` và test x86 cần KVM.

## ARM64 đã chạy được (mục §7 và §11 của AGENTS.md đã cũ)

Port ARM64 không còn là "tương lai": có đăng nhập, shell, FAT16, sudo, reboot/shutdown trên QEMU virt.
Còn thiếu framebuffer, lõi phụ (PSCI) và daemon ACPI/Mouse. Đọc [docs/ARM64.md](docs/ARM64.md) (toolchain,
layout, trạng thái, lưu ý alignment/ngắt/vector) trước khi đụng vào.

Hệ quả khi sửa code chung:

- **Đăng ký unit mới:** ngoài hai script ở §5.1b, unit generic mà ARM64 dùng phải thêm vào `GENERIC_MODULES`
  trong `build_arm64.sh`; unit arch ARM64 vào `PAS_MODULES`.
- **`arch_hal` / `arch_interface`** có bản song song ở `src/arch/arm64/` (che bản x86 vì `-Fu` đặt cuối).
  Đổi interface phải sửa cả hai.
- **App dùng chung mã nguồn:** `login_app`, `shell_app`, `fat16_app`, `memtest_app` build cho cả hai kiến trúc.
  `src/user/arm64/app_api.pas` phải giữ cùng interface với `src/apps/app_api.pas`.
- Code generic hỏi trạng thái ngắt bằng `Arch_InterruptsEnabled`, không test bit 9 của flags.
- Chọn loader theo định dạng file (PE trên x86_64, ELF trên ARM64) ở `program_loader.pas`.

## Môi trường build

- `.fpc/fpc.cfg` (được git theo dõi) hard-code đường dẫn RTL Win64
  `/home/nekkochan/.local/share/fpc-win64/...` và liệt kê các `-Fusrc/...`.
- `shell.nix` / `.envrc` còn từ thời bflat, và `shellHook` **ghi đè** `.fpc/fpc.cfg` bằng đúng một dòng `-Fu`,
  làm mất các đường dẫn `src/`. Nếu FPC báo không tìm thấy unit, kiểm tra `git diff .fpc/fpc.cfg` trước.
- Toolchain ARM64 nằm ở `~/.local/share/fpc-aarch64` (đổi bằng `FPC_A64`).
- Trên máy Gentoo này (cài 2026-12-16, không cần root): FPC 3.2.2 ở `~/.local/share/fpc` (link `fpc`, `ppcx64`
  trong `~/.local/bin`), RTL Win64 ở `~/.local/share/fpc-win64`, `xxd` ở `~/.local/bin`.
- Build cần `-Sc` (toán tử `+=`) từ cấu hình FPC toàn cục (`~/.fpc.cfg` có `-Sgic`), vì `.fpc/fpc.cfg` không bật.
  Thiếu thì lỗi `memmap_scan.pas(78,20) Error: Illegal expression`.
- Toolchain ARM64 (`ppca64`) chưa được cài trên máy này.

## Tài liệu

| File | Độ tin cậy |
|---|---|
| `AGENTS.md`, `docs/ARM64.md` | hiện hành (trừ các điểm nêu trên) |
| `docs/PASCAL_PORTING.md` | khung unit Pascal vẫn dùng được; phần port từ C# là lịch sử |
| `README.md`, `ARCHITECTURE.md` | **cũ**: còn mô tả C#/bflat, đừng làm theo |
