# Đặc tả R1: `mm_frame` — bộ cấp khung vật lý

Trạng thái: **bản nháp, đã chốt Q1–Q4 (xem §10)**. Thay `src/kernel/pas/pmm.pas`. Xem [OVERHAUL_PLAN.md](../OVERHAUL_PLAN.md) §3 R1.

## 1. Trách nhiệm

`mm_frame` biết **mỗi khung RAM đang ở trạng thái nào** và đưa khung cho người cần. Nó:

- cấp khung đơn và khối khung liên tục (theo luỹ thừa của 2 bên trong, trả đúng số yêu cầu);
- đếm tham chiếu từng khung (nhiều không gian địa chỉ cùng map một khung);
- ghi lại **khung đang được dùng làm gì và của ai** (cho kế toán, hạn mức, kiểm tra);
- giữ phần dự trữ cho kernel để người dùng không làm kernel hết bộ nhớ;
- tự kiểm tra được bất biến của chính nó.

Nó **không** làm: map vào không gian địa chỉ (R2), cấp đối tượng nhỏ (R3), đổi chủ khung hay quyết định hạn mức (R2 quyết, R1 chỉ đếm), hồi phục/swap.

## 2. Mô hình dữ liệu

Một **bản ghi 24 byte cho mỗi khung**. Bản ghi nằm trong các **phần (section)**, mỗi phần phủ một đoạn liên tục của RAM và có mảng riêng; chỉ số trong phần = `pfn − BasePfn` của phần. RAM bắt đầu ở địa chỉ cao (SoC nhúng hay đặt RAM tại 0x4000_0000…) hoặc có lỗ hổng lớn **không** tốn bản ghi cho phần trống. Tra phần theo `pfn` bằng bảng chỉ mục thô (mỗi ô 128 MiB). Bố cục bản ghi:

```
TFrame = packed record      { 16 byte }
  Ref:    Cardinal;   { số chủ; 0 = không ai giữ }
  State:  Byte;       { FREE, USED, RESERVED }
  Kind:   Byte;       { mục đích khi USED: KERNEL, USER_DATA, USER_CODE, PAGETABLE, DMA, DEVICE, SHARED }
  Order:  Byte;       { khi FREE và là đầu khối buddy: bậc của khối }
  Zone:   Byte;       { DMA32 hoặc NORMAL }
  Owner:  Cardinal;   { chỉ số process sở hữu (0 = kernel) }
  Link:   Cardinal;   { khi FREE: pfn của khối kế trong danh sách (chỉ dùng cho khối đầu) }
end;
```

Danh sách tự do là **mảng chỉ số** (`Link`, một chiều) trong mỗi bậc; xoá giữa danh sách (để gộp buddy) cần `Prev`, nên thêm `Prev: Cardinal` và bản ghi thành **20 byte → làm tròn 24**. Đánh đổi chọn: dùng danh sách hai chiều, **24 byte/khung = 0,59% RAM** (24 MiB cho 4 GiB, 384 MiB cho 64 GiB). Xem câu hỏi mở Q1.

**Không có `Ref` nhỏ hơn 32 bit:** tràn đếm là lỗi trả về, không bão hoà ngầm như `Pmm_RefPage` ở 255.

### Bất biến

I1. `State = FREE` ⇔ khung nằm trong đúng một khối buddy tự do; khối đó có `Order` ở khung đầu và mọi khung cuối thuộc cùng zone.
I2. `State = FREE` ⇒ `Ref = 0`. `State = USED` ⇒ `Ref ≥ 1`. `State = RESERVED` ⇒ `Ref` không bao giờ đổi.
I3. Khối tự do bậc `k` có địa chỉ chia hết cho `2^k` khung; hai buddy cùng bậc cùng tự do **không bao giờ** cùng tồn tại (luôn đã gộp).
I4. Tổng khung `FREE` đếm theo danh sách = `FreeTotal` (bộ đếm) = tổng khung trong các khối tự do.
I5. Mỗi khung thuộc đúng một zone; khối không vắt qua ranh giới zone.
I6. Khung chỉ rời `USED` về `FREE` khi `Ref` về 0 (và cùng lúc đó mới gộp buddy).

`MmFrame_CheckInvariants` kiểm I1–I6 bằng cách duyệt toàn bộ danh sách và toàn bộ mảng; trả về số vi phạm và in vị trí.

## 3. Vùng nhớ và dự trữ

Khởi tạo nhận **danh sách vùng đã chuẩn hoá** (không phụ thuộc UEFI/Device Tree):

```
TMemRegion = { Base: QWord; Pages: QWord; Kind: USABLE | RESERVED }
```

Arch chuyển bản đồ của nó (UEFI memory map, DTB, …) sang dạng này. `mm_frame` tự đặt mảng `TFrame` vào vùng USABLE lớn nhất rồi đánh dấu chính vùng đó RESERVED.
Arch còn truyền danh sách **khung cố định** phải giữ RESERVED dù nằm trong vùng USABLE (x86: khung 0, SMP trampoline và hộp thư tại khung 8–9; ARM64/RISC-V: vùng DTB, v.v.).

**Zone:** `DMA32` (địa chỉ < 4 GiB) và `NORMAL` (còn lại). Máy nhỏ hơn 4 GiB chỉ có DMA32. Cờ `MMF_DMA32` buộc cấp từ DMA32 (cần cho PML4 mà trampoline SMP nạp bằng CR3 32 bit, và thiết bị DMA 32 bit). Không có cờ ấy thì ưu tiên `NORMAL`, hết thì rơi sang `DMA32`.

**Dự trữ kernel (`KernelReserve`):** khi số khung tự do ≤ `KernelReserve` (mặc định `clamp(1% RAM, 64 khung, 1024 khung)` và **không quá 10% RAM**, nên máy 16 MiB dự trữ khoảng 1,6 MiB chứ không ăn nửa bộ nhớ), cấp phát **không** mang cờ `MMF_KERNEL` bị từ chối. Nhờ vậy một tiến trình ngốn bộ nhớ không làm kernel không cấp nổi một trang bảng trang.

## 4. API

Địa chỉ trả về là **địa chỉ vật lý của khung** (0 = thất bại; khung 0 luôn RESERVED nên 0 không phải khung hợp lệ).

```
procedure MmFrame_Init(regions: Pointer; count: Cardinal; pinned: Pointer; pinnedCount: Cardinal);

function  MmFrame_Alloc(pages: QWord; flags: Cardinal; kind: Byte; owner: Cardinal): QWord;
            { khối liên tục, căn theo luỹ thừa 2 ≥ pages; phần dư trả lại ngay; mỗi khung Ref=1 }
function  MmFrame_Free(phys: QWord): Integer;
            { bớt một chủ của MỘT khung; về 0 thì trả khung và gộp buddy }
function  MmFrame_Ref(phys: QWord): Integer;
            { thêm một chủ; lỗi nếu khung không USED hoặc đếm sắp tràn }
function  MmFrame_Info(phys: QWord; out ref: Cardinal; out kind: Byte; out owner: Cardinal): Integer;

function  MmFrame_FreeCount: QWord;       function MmFrame_TotalCount: QWord;
function  MmFrame_OwnedCount(owner: Cardinal): QWord;   { kế toán cho R2 }
function  MmFrame_CheckInvariants: Cardinal;
```

Cờ: `MMF_ZERO` (xoá về 0 trước khi trả, mặc định cho trang người dùng), `MMF_DMA32`, `MMF_KERNEL` (được dùng phần dự trữ).
Mã trả về của `Free/Ref/Info`: `MM_OK`, `MM_E_BADADDR` (không thẳng hàng hoặc ngoài RAM), `MM_E_NOTUSED` (đã free/ chưa cấp), `MM_E_RESERVED`, `MM_E_OVERFLOW`.
**Mọi lỗi đều không đổi trạng thái** và không dừng kernel; người gọi quyết định xử lý (log, kết thúc process sai…). Free của khung RESERVED trả `MM_E_RESERVED`, không bao giờ lờ đi như `Pmm_FreePage` (đã chốt, §10 Q4). (Bên ngoài, tiến trình huỷ không gian địa chỉ chứa khung thiết bị sẽ do R2 tự bỏ qua VMA loại DEVICE, không trông vào việc R1 im lặng.)

**Khối liên tục được giải phóng từng khung.** `Alloc(16 trang)` cho 16 khung độc lập (mỗi khung `Ref=1`); mỗi khung `Free` riêng, buddy tự gộp lại khi cả khối về tự do. Giữ đúng tập quán hiện nay (syscall_core, console giải phóng từng trang) mà không cần khái niệm "khối" ở API.

## 5. Đồng thời

- **Khoá zone** (spinlock, tắt ngắt trong lúc giữ) bảo vệ danh sách buddy, bản ghi `TFrame` thuộc zone đó và các bộ đếm.
- **Bộ đệm theo lõi** cho khung đơn, làm ngay từ R1 (§10 Q3). Mỗi lõi có một bộ đệm với **spinlock riêng** (gần như không tranh chấp: chỉ lõi chủ lấy nó, trừ lúc bị thu hồi). Lấy khung: tắt ngắt → khoá bộ đệm lõi mình → pop; rỗng thì nạp cả lô từ zone bằng **một** lần lấy khoá zone. Free tương tự (đầy thì đổ nửa lô về zone, gộp buddy trong lúc giữ khoá zone).
  - **Kích thước tỷ lệ theo RAM và số lõi:** `lô = clamp(FrameTotal / (64 × lõi_online), 2, 32)`. Không bao giờ giữ quá khoảng 1,5% RAM trong bộ đệm.
  - **Thu hồi khi hết:** khi zone không cấp nổi, người gọi lấy lần lượt khoá bộ đệm các lõi khác, rút hết khung về zone rồi thử lại một lần. Nhờ đó bộ đệm không bao giờ làm một lần cấp lẽ ra thành công bị thất bại (quan trọng khi RAM thấp).
  - Khung nằm trong bộ đệm vẫn là `USED`, `Ref=1`, `Kind=CACHED` (I2 giữ; `CheckInvariants` biết `CACHED` và đếm chúng vào `FreeCount`).
- **Thứ tự khoá (duy nhất):** tắt ngắt → khoá bộ đệm lõi (chỉ số nhỏ → lớn khi thu hồi) → khoá zone. Không giữ khoá nào khi **xoá về 0 / tô mẫu** khung: khung đã được lấy ra khỏi danh sách trước khi xoá, và chỉ đưa lại sau khi xong.
- Không gọi `Alloc/Free` từ ngắt trong phiên bản này (ngữ cảnh ngắt không cấp phát). Đặc tả sẽ mở rộng nếu R5 cần.
- `Ref/Free` cho cùng một khung lấy khoá zone; chấp nhận tranh chấp ở bước đầu, đo sau khi stress (nếu nóng: thêm đếm nguyên tử, cần HAL `Hal_AtomicCmpXchg32`).

## 6. Hợp đồng với `arch/` (`mm_platform`)

`mm_frame.pas` chỉ `uses mm_platform`, một unit mỏng mà **mỗi bản dựng chọn bằng đường `-Fu`** (cách `arch_hal` đang làm):

```
function  MmPlat_CoreId: Cardinal;
function  MmPlat_IrqSave: QWord;            procedure MmPlat_IrqRestore(state: QWord);
procedure MmPlat_Lock(var l: Cardinal);     procedure MmPlat_Unlock(var l: Cardinal);
function  MmPlat_PhysToVirt(phys: QWord): Pointer;   { hiện là đồng nhất; R2g sẽ đổi }
procedure MmPlat_Log(msg: PWord);           { chỉ cho thông báo lỗi nghiêm trọng }
```

`src/arch/x86_64/mm_platform.pas` (dùng `Hal_*`/spinlock hiện có), `src/arch/arm64/mm_platform.pas`, và **`test/host/mm_platform.pas`** (khoá giả, một lõi hoặc nhiều luồng thật bằng `TThread` để thử đua).

## 7. Cách chuyển (bước 5 trong OVERHAUL_PLAN §2)

1. Viết `mm_frame.pas` + `mm_platform` x86, **chưa nối**; host test chạy độc lập.
2. `pmm.pas` đổi thân: các hàm `Pmm_*` gọi `MmFrame_*` (lớp mỏng). Boot, `make test`.
   Ánh xạ: `Pmm_AllocatePage` → `Alloc(1, ZERO or KERNEL, KERNEL, 0)`; `Pmm_AllocatePageBelow4GB` thêm `DMA32`; `Pmm_AllocateContiguousPages(n)` → `Alloc(n, ZERO or KERNEL…)`; `Pmm_FreePage` → `Free`; `Pmm_RefPage` → `Ref`.
3. Đổi dần từng nơi gọi sang `MmFrame_*` với `kind`/`owner`/cờ đúng (trang người dùng **không** mang `MMF_KERNEL`, để dự trữ có tác dụng).
4. Hết nơi gọi `Pmm_*` thì xoá `pmm.pas`, `memmap_scan.pas` (phần chuyển bản đồ chuyển vào `arch`).

**Tạm thời, vi phạm §4 có chủ ý:** lớp `pmm.pas` bỏ qua free/ref của khung ngoài RAM hoặc RESERVED (tiến trình `MapPhys` khung thiết bị rồi chết) và in tối đa 16 dòng `pmm: ignored free...` lên serial để thấy ai gọi. Việc này bị xoá cùng `pmm.pas` khi R2 bỏ qua VMA loại DEVICE; sau đó `MM_E_RESERVED`/panic áp dụng đầy đủ.

Giữ `PMM_DEBUG`: trong `mm_frame` thành `MMF_DEBUG` (tô `$DE` khi free, kiểm khi cấp, `CheckInvariants` định kỳ).

## 8. Kiểm chứng

**Host test** (`test/host/mm_frame_test.pas`, biên dịch bằng FPC native Linux; đã xác nhận FPC chạy được trên máy này):

| Test | Ý nghĩa |
|---|---|
| Cấp rồi free hết, lặp | trạng thái quay về y hệt (so mảng `TFrame` và `FreeCount`) |
| Ngẫu nhiên 10⁶ bước (Alloc nhiều kích cỡ / Free / Ref) với `CheckInvariants` sau mỗi N bước | mọi bất biến giữ |
| Cấp tới hết bộ nhớ, free ngược thứ tự | gộp buddy đúng, `Alloc(lớn nhất)` lại thành công |
| Dự trữ kernel | cấp không-kernel thất bại khi chạm ngưỡng, cấp kernel vẫn được |
| Zone | `MMF_DMA32` không bao giờ trả khung ≥ 4 GiB |
| Lỗi | double free, free khung RESERVED, free địa chỉ lệch, `Ref` quá `$FFFFFFFF`: mỗi cái trả đúng mã **và** `CheckInvariants` vẫn 0 |
| Đa luồng thật (nhiều `TThread` Alloc/Free) | không mất khung, không hai chủ cùng một khung |
| Kế toán | `OwnedCount` đúng sau chuỗi Alloc/Free/Ref |

**QEMU:** `make test` giữ nguyên; thêm kiểm `FreeCount` trước/sau một chu kỳ boot→login→tắt (không rò); vòng stress 100 lần boot với `MMF_DEBUG` bật.

## 9. Chính sách lỗi nghiêm ngặt (fail-stop có chẩn đoán)

Lỗi không tái tạo được và lỗ hổng bảo mật thường bắt nguồn từ việc **lờ đi một trạng thái sai rồi chạy tiếp**. Quy tắc:

1. **Phân loại người gọi.** Địa chỉ do *tiến trình người dùng* điều khiển không bao giờ tới `MmFrame_*` mà chưa qua R2 kiểm tra; nếu vẫn tới thì đó là lỗi kernel.
2. **Lỗi kernel là panic có chẩn đoán**, không phải mã trả về lờ đi: double free, free khung RESERVED hoặc sai chủ, `Ref`/`Free` khung không `USED`, tràn đếm, bất biến vỡ khi `MMF_DEBUG`. Panic in thao tác, địa chỉ khung, `Kind`/`Owner` hiện tại, và **vòng ghi 256 thao tác cuối** (`op, phys, owner, lõi, tick, địa chỉ gọi`). Một lần chạy đủ để biết ai làm hỏng, không cần tái tạo.
3. Hàm vẫn trả mã lỗi (cho kiểm tra thăm dò, ví dụ R2 hỏi "khung này của ai?"), nhưng `MmFrame_Free/Ref` ở chế độ `MMF_STRICT` (**mặc định bật cả bản release**) đổi mọi mã lỗi thành panic. Chỉ test host tắt `MMF_STRICT` để kiểm mã trả về.
4. Khung vừa free bị tô mẫu và kiểm khi cấp lại (`MMF_DEBUG`); khung cấp cho người dùng luôn được xoá (không rò dữ liệu giữa tiến trình).
5. Mọi sửa `TFrame` nằm trong **một** hàm cho mỗi chuyển trạng thái; bảng chuyển hợp lệ ghi trong mã và kiểm khi chuyển.

## 10. Quyết định đã chốt

| # | Quyết định |
|---|---|
| Q1 | Bản ghi 24 byte/khung. Máy 16 MiB tốn 96 KiB (0,59%), 64 MiB tốn 384 KiB. |
| Q2 | Dự trữ kernel tỷ lệ theo RAM, có trần 10% (§3). |
| Q3 | **Bộ đệm theo lõi làm ngay trong R1**, có thu hồi và kích thước tỷ lệ (§5); tinh chỉnh bằng số đo sau. |
| Q4 | **Free khung RESERVED là lỗi nghiêm trọng, không lờ đi** (§9). R2 phải chủ động không giải phóng vùng thiết bị. |

## 11. RAM thấp và thiết bị nhúng

- **Điều kiện cần:** thiết bị có **MMU** và trang 4 KiB (cô lập Ring 3 cần MMU). MCU không MMU (Cortex-M…) nằm ngoài phạm vi.
- **Sàn mục tiêu của bộ cấp khung:** ổn định từ **16 MiB** RAM (metadata 96 KiB, dự trữ ~1,6 MiB).
- **Sàn thực tế của cả hệ điều hành hôm nay cao hơn** vì thành phần khác, không phải bộ cấp khung: heap kernel tối thiểu 4 MiB, bộ đệm màn hình `CONSOLE.EXE` ~3,7 MiB (có đường lui không bộ đệm), mảng thread, stack 16 KiB mỗi thread, vòng console 260 KiB. R2/R3 sẽ co theo RAM.
- **Cổng bắt buộc:** QEMU chạy bộ test với `-m 64M`, `-m 32M`, `-m 16M` (sau R2/R3); mục tiêu 16 MiB boot tới shell, hết bộ nhớ báo lỗi chứ không treo hay panic bất định.
- **RAM không bắt đầu từ 0 hoặc có lỗ hổng lớn:** xử lý bằng các phần (§2), không dùng một mảng phủ `0..max`.
- **Ít RAM nhiều lõi:** bộ đệm co theo RAM và số lõi (§5); thu hồi đảm bảo bộ đệm không làm cấp phát thất bại sai.
