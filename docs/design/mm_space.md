# Đặc tả R2: `mm_space` — không gian địa chỉ

Trạng thái: **bản nháp, chờ duyệt các quyết định ở §11**. Thay `src/arch/x86_64/vmm.pas` và phần page-walk/IsUserRange trong `arch_hal`/`syscall_core`.
Xem [OVERHAUL_PLAN.md](../OVERHAUL_PLAN.md) §3 R2 và [mm_frame.md](mm_frame.md) (R1, đã xong).

## 1. Trách nhiệm

`mm_space` là **nơi duy nhất** trong kernel được ghi bảng trang của một tiến trình, và là nơi duy nhất biết "địa chỉ ảo này thuộc về cái gì". Nó:

- giữ danh sách vùng (VMA) của một không gian địa chỉ và bảng trang tương ứng, luôn khớp nhau;
- áp quyền (R/W/X/User) từ **loại vùng**, không từ cờ do người gọi truyền: không có đường tạo trang vừa ghi vừa thực thi;
- cung cấp `CopyFromUser`/`CopyToUser`/`UserStringLen` dựa trên VMA, thay `IsUserRange` đi dò bảng trang;
- bảo đảm TLB của mọi lõi đang chạy không gian đó không giữ ánh xạ cũ sau khi gỡ map hay hạ quyền;
- đếm và giới hạn số khung của từng không gian;
- giải phóng đúng những gì nó sở hữu khi huỷ (qua đếm tham chiếu của R1).

Nó **không** làm: cấp khung (R1), cấp đối tượng nhỏ (R3), lập lịch hay đổi thread (R5), quyết định ai được map gì (R6/syscall quyết rồi gọi vào), swap hay demand paging (chỗ cho nó được chừa, §10).

## 2. Mô hình dữ liệu

```
TVmaKind = (VMA_CODE, VMA_RODATA, VMA_DATA, VMA_STACK, VMA_HEAP, VMA_SHARED, VMA_MMIO, VMA_DMA, VMA_GUARD);
TVma     = { Lo, Hi: QWord;  { [Lo, Hi), căn trang }
             Kind: TVmaKind;
             Owned: Boolean;  { khung do Space này cấp và phải trả khi huỷ (đảo lại: khung mượn qua MapPhys) }
             Tag: Cardinal }  { định danh cho người gọi (ví dụ id buffer chia sẻ) }
TSpace   = { Root: QWord;     { khung gốc bảng trang, mờ với phần còn lại }
             Vmas: mảng đã sắp xếp theo Lo, tối đa MAX_VMAS (256) }
             FrameCount, FrameLimit: QWord;  Owner: Cardinal (process, serial);
             CoreMask: QWord; Lock: spinlock; State: ALIVE | DYING }
```

**Quyền suy ra từ loại**, một bảng duy nhất:

| Loại | R | W | X | User | Ghi chú |
|---|---|---|---|---|---|
| CODE | ✓ | | ✓ | ✓ | |
| RODATA | ✓ | | | ✓ | NX |
| DATA, STACK, HEAP | ✓ | ✓ | | ✓ | NX |
| SHARED | ✓ | ✓ | | ✓ | NX; khung có ≥ 2 chủ |
| MMIO | ✓ | ✓ | | ✓ | NX, kiểu bộ nhớ UC |
| DMA | ✓ | ✓ | | ✓ | NX, đã cấp từ vùng DMA32 |
| GUARD | | | | | không map; ghi nhận để lỗi trang báo "chạm guard" |

W và X không bao giờ cùng bật (W^X). `Space_Protect` (đổi quyền) chỉ chuyển giữa loại cùng họ; muốn đổi CODE↔DATA phải unmap rồi map lại.

### Bất biến

S1. VMA không chồng nhau, sắp theo `Lo`, mỗi VMA nằm trọn trong vùng user của kiến trúc và căn trang.
S2. Mỗi lá bảng trang present của vùng user nằm trong đúng một VMA không phải GUARD; mọi trang của VMA không phải GUARD hoặc present hoặc (khi có demand paging) được đánh dấu "chưa có".
S3. Quyền của lá = quyền suy ra từ `Kind` (bảng trên); không lá nào W∧X; mọi lá user có User, không lá kernel có User.
S4. Khung mà một lá trỏ tới có `Ref ≥ 1` trong `mm_frame`; khung `Owned` có đúng một chủ là Space này (hoặc nhiều hơn nếu SHARED).
S5. `FrameCount` = số khung thuộc Space (lá `Owned` + khung bảng trang), và `FrameCount ≤ FrameLimit`.
S6. Mọi khung bảng trang của Space có `Kind = PAGETABLE` và `Owner` = process của Space.
S7. Sau khi `Space_Unmap`/`Space_Protect` (hạ quyền) trả về, không lõi nào trong `CoreMask` còn đọc được bản dịch cũ (TLB đã bị shootdown và xác nhận).
S8. Không có lá nào trỏ vào khung có `State ≠ USED` (RESERVED chỉ dành cho MMIO có VMA `MMIO`).

`Space_CheckInvariants` duyệt VMA và toàn bộ bảng trang, kiểm S1–S8, trả số vi phạm. Chạy sau mỗi syscall bộ nhớ khi `SPACE_DEBUG`.

## 3. API

```pascal
function  Space_Create(owner: Cardinal; limit: QWord; out sp: PSpace): Integer;
function  Space_Destroy(sp: PSpace): Integer;                       { hoãn nếu còn lõi chạy nó: xem §5 }

{ Map: tìm chỗ hoặc dùng hint. Quyền do Kind. Trả địa chỉ ảo hoặc 0 + mã lỗi. }
function  Space_MapAnon(sp: PSpace; hint, pages: QWord; kind: TVmaKind; tag: Cardinal; out va: QWord): Integer;
function  Space_MapPhys(sp: PSpace; hint: QWord; phys, pages: QWord; kind: TVmaKind; out va: QWord): Integer;   { MMIO/DMA/khung mượn }
function  Space_MapShared(sp: PSpace; src: PSpace; srcVa, pages: QWord; out va: QWord): Integer;                 { thêm một chủ cho khung }
function  Space_MapFixed(sp: PSpace; va, pages: QWord; kind: TVmaKind; frames: Pointer): Integer;                { loader ELF }
function  Space_Unmap(sp: PSpace; va, pages: QWord): Integer;
function  Space_Protect(sp: PSpace; va, pages: QWord; kind: TVmaKind): Integer;

{ Truy cập bộ nhớ user từ kernel. Chỉ đi qua VMA; không tin gì trong bảng trang. }
function  Space_CopyFromUser(sp: PSpace; dst: Pointer; src, len: QWord): Integer;
function  Space_CopyToUser(sp: PSpace; dst: QWord; src: Pointer; len: QWord): Integer;
function  Space_UserStringLen(sp: PSpace; src, maxLen: QWord; out len: QWord): Integer;

function  Space_Activate(sp: PSpace): Integer;                        { nạp vào lõi hiện tại, cập nhật CoreMask }
procedure Space_Deactivate(sp: PSpace);
function  Space_Resolve(sp: PSpace; va: QWord; out phys: QWord; out kind: TVmaKind): Integer;   { cho lỗi trang và HV }
function  Space_CheckInvariants(sp: PSpace): Cardinal;
```

**Mã lỗi** là số âm có tên (`SP_E_NOMEM`, `SP_E_LIMIT`, `SP_E_RANGE`, `SP_E_OVERLAP`, `SP_E_KIND`, `SP_E_DYING`, `SP_E_FAULT`). Hết khung hay vượt hạn mức là `SP_E_NOMEM`/`SP_E_LIMIT` trả về được, **không** panic.

**Giới hạn người dùng trong một lần gọi:** `pages ≤ SP_MAX_CALL_PAGES` (4096); số VMA ≤ `MAX_VMAS`. Mọi phép tính `va + pages*4096` qua một hàm kiểm tràn duy nhất (`SpaceRangeOk`: không quấn vòng, trong vùng user 47 bit). Hàm này có chứng minh trong `formal/` (xem §10).

## 4. Hợp đồng với `arch/` (`mm_arch`)

`mm_space` chỉ nói chuyện với bảng trang qua một giao diện mỏng, mỗi kiến trúc cài một bản:

```
MmArch_NewRoot(var root: QWord): Integer           { cấp khung gốc, chép phần kernel (xem Q3) }
MmArch_FreeRoot(root: QWord)                       { trả khung gốc + mọi bảng trung gian user }
MmArch_SetLeaf(root, va, phys: QWord; perm: Cardinal): Integer   { có thể cấp bảng trung gian; trả E_NOMEM }
MmArch_ClearLeaf(root, va: QWord): QWord           { trả khung cũ hoặc 0 }
MmArch_GetLeaf(root, va: QWord; out phys: QWord; out perm: Cardinal): Boolean
MmArch_Activate(root: QWord)  /  MmArch_FlushLocal(va)  /  MmArch_FlushAllLocal
MmArch_UserTop: QWord;  MmArch_UserBottom: QWord   { vùng user hợp lệ, canonical }
```

`perm` là bốn bit khai báo ở một nơi (R,W,X,U); mỗi arch dịch sang PTE của nó (x86: NX/RW/US; ARM64: UXN/AP; RISC-V: R/W/X/U). W^X được **kiểm lại ở `MmArch_SetLeaf`** (từ chối W∧X) như hàng rào thứ hai.

Quy tắc cứng cho `MmArch_*` x86_64, rút từ lỗi đã gặp:

- **Không bao giờ coi một entry PD/PDPT có PS=1 là con trỏ tới bảng con.** Bản `Vmm_MapPageIn` cũ làm vậy và ghi PTE vào RAM thật khi stack của AP rơi vào trang 2 MiB danh tính (HV bắt được ngày 2026-12-19; bản vá hiện tại chỉ *bỏ qua im lặng*). Bản mới: vùng user không bao giờ nằm dưới trang lớn; nếu `SetLeaf` gặp trang lớn ở đường đi thì trả `SP_E_RANGE` và ghi log, không im lặng.
- Địa chỉ ảo ≥ 2^47 hay không canonical bị từ chối **trước** khi tách chỉ số bảng (chỉ số bảng chỉ lấy 9 bit/tầng: địa chỉ hỏng sẽ bị gấp về địa chỉ khác; cùng họ với lỗi `Ept_Query` đã sửa).
- Bảng trung gian chỉ mang `P|W|U` (không NX ở tầng trung gian, NX chỉ đặt ở lá); xoá lá thì không tự thu bảng trung gian ngay (thu khi huỷ Space hoặc khi `Space_Compact`).

## 5. Đồng thời, TLB và vòng đời

**Khoá:** một spinlock mỗi `Space` bảo vệ VMA và bảng trang của nó. Thứ tự khoá toàn kernel: `Space.Lock` → khoá `mm_frame`. Không giữ `Space.Lock` khi tô/zero khung lớn (zero khung **trước** khi lấy khoá, giữ trong biến cục bộ) và không bao giờ giữ khi gọi vào scheduler.

**CoreMask:** `Space_Activate` đặt bit lõi, `Space_Deactivate` xoá (R5 gọi ở mỗi lần chuyển thread: một lệnh nguyên tử).

**TLB shootdown (S7):** `Unmap`/`Protect` hạ quyền làm theo thứ tự cố định: (1) ghi bảng trang; (2) `FlushLocal`; (3) với mỗi lõi khác trong `CoreMask`: IPI `Hal_TlbShootdown(core, va, pages)` và chờ xác nhận có hạn; (4) **chỉ sau đó** mới trả khung cho `mm_frame`. Nếu hết hạn chờ: panic có chẩn đoán (lõi bị kẹt), không bỏ qua. Nâng quyền và map mới không cần shootdown (không có bản dịch cũ để mất; lỗi trang thừa được xử lý thành "thử lại").

**Vòng đời / `Space_Destroy`:** đặt `DYING` (mọi map mới trả `SP_E_DYING`), chờ `CoreMask = 0` (R5 gọi Destroy từ reaper, **sau khi** thread cuối rời lõi); rồi duyệt VMA `Owned` trả khung, gỡ khung mượn (MMIO/DMA mượn: chỉ bớt tham chiếu), `MmArch_FreeRoot`. Phần kernel của root là bản chép nên không giải phóng chúng. `Space_Destroy` gọi hai lần là lỗi trả về, không phải corruption.

## 6. Truy cập bộ nhớ user

`CopyFromUser`/`CopyToUser`:
1. Kiểm `SpaceRangeOk` (không tràn, trong vùng user).
2. Duyệt VMA phủ `[src, src+len)`: mọi byte phải thuộc VMA có quyền R (hoặc W cho CopyToUser) và **không** phải GUARD; khoảng trống giữa hai VMA = `SP_E_FAULT`.
3. Sao chép theo từng trang bằng cách `MmArch_GetLeaf` rồi truy cập qua ánh xạ danh tính của kernel (không dùng địa chỉ user trực tiếp từ kernel): không có page fault trong lúc sao chép, không có TOCTOU với `Unmap` vì giữ `Space.Lock` suốt thao tác (giới hạn `len ≤ SP_MAX_COPY` = 64 KiB mỗi lần; lớn hơn thì người gọi chia khúc).
4. Nếu một lá không present (demand paging tương lai): trả `SP_E_FAULT` ở bản đầu.

`Space_UserStringLen` đọc theo trang, dừng ở NUL hoặc `maxLen`; trả `SP_E_RANGE` nếu không thấy NUL trong `maxLen`. Thay `IsUserString`.

Kết quả: `IsUserRange(ptr, len, write)` biến mất; syscall nhận con trỏ user **luôn** đi qua `Space_Copy*` và không bao giờ giữ con trỏ user qua một lần nhả khoá.

## 7. Hạn mức và kế toán

`FrameLimit` của mỗi Space đặt khi tạo (mặc định theo loại tiến trình; daemon hệ thống có trần cao hơn). `FrameCount` tăng khi cấp khung dữ liệu hoặc khung bảng trang cho Space, giảm khi trả. Vượt trần: `SP_E_LIMIT`. Tổng theo process cũng đối chiếu được với `MmFrame_OwnedCount(owner)` (kiểm chéo trong `Space_CheckInvariants`: hai số phải bằng nhau).

Các giới hạn cũ trong AGENTS.md §3.2b (AllocMem ≤ 256 trang, MapPhys ≤ 256, AllocDma ≤ 16, FreeMem ≤ 256, chia sẻ ≤ 4096) trở thành tham số của syscall, không phải hằng số rải rác trong `syscall_core`.

## 8. Cách chuyển (từng bước, mỗi bước chạy `make test` và `make host-test`)

1. **Khung trống:** thêm `mm_space.pas` (lõi thuần: VMA + bất biến + `SpaceRangeOk`), host test trên bảng trang giả (`MmArch` giả bằng mảng). *Chưa nối vào kernel.*
2. **`MmArch_x86_64`:** cài giao diện §4 bằng cách bọc `vmm.pas` hiện có, có kiểm PS=1 tường minh. Chưa đổi ai.
3. **Loader ELF (`elf_loader.pas`)** dùng `Space_MapFixed`. Kiểm: toàn bộ app khởi động, smoke.
4. **`AllocMem/FreeMem/CreateSharedBuffer`** (`syscall_core`) dùng `Space_*`; `HeapBase` bump-pointer thành tham số nội bộ của Space.
5. **`MapPhys/AllocDma`** dùng `Space_MapPhys` (VMA MMIO/DMA).
6. **Đường user-copy:** thay `IsUserRange`/`IsUserString` bằng `Space_Copy*` từng syscall một (có lint: `grep IsUserRange` phải ra rỗng).
7. **Scheduler/stack thread** dùng `Space_MapFixed` cho stack kernel và guard (chuẩn bị R4/R5).
8. **TLB shootdown thật** (`Hal_TlbShootdown`) và bật `SPACE_DEBUG` kiểm bất biến sau mỗi syscall bộ nhớ.
9. **Xoá `vmm.pas`** và các hàm `Hal_*` cũ; ARM64 viết `MmArch_arm64`.

Cách này giữ kernel chạy được sau **mỗi** bước; không có bước nào cần "lớn nổ".

## 9. Kiểm chứng

- **Host test (`test/host/mm_space_test.pas`)** trên `MmArch` giả: map/unmap/protect ngẫu nhiên hàng triệu bước, sau mỗi bước `Space_CheckInvariants = 0`; so từng trang với mô hình tham chiếu (như `hv_ept_prop`); thử bể khung cạn giữa chừng (trạng thái vẫn hợp lệ, không rò khung); thử range quấn vòng và ≥ 2^47; thử CopyFromUser vắt qua hai VMA và qua khoảng trống.
- **Lean (`formal/NekkoFormal/Space.lean`):** (a) `SpaceRangeOk` đúng với mọi QWord (không quấn vòng, kết quả trong vùng user); (b) VMA luôn không chồng nhau qua `map`/`unmap`/`protect`; (c) W^X: không chuỗi thao tác nào tạo VMA vừa W vừa X; (d) `Space_CopyFromUser` chỉ đụng byte nằm trong VMA có quyền R. Đặc tả phẳng như `EptSpec.lean`, nối với mã bằng host test đối chiếu.
- **HV (`opt/nekko_hv`):** H4 `ProtectRange` đăng ký khung bảng trang và mã kernel là chỉ-đọc ở EPT; mọi ghi vào khung PAGETABLE từ ngoài `mm_space` thành vi phạm EPT có dump. R2 cung cấp danh sách khung PAGETABLE cho HV qua hypercall (đã có chỗ: hypercall 3 dành cho `ProtectRange`). Đây là cách chứng minh "không chỗ nào ngoài `mm_space` ghi bảng trang" bằng thực nghiệm, không chỉ bằng đọc mã.
- Test hệ thống: `make test` + bộ stress; `SPACE_DEBUG` bật trong test.

## 10. Chỗ chừa cho tương lai

- **Demand paging / copy-on-write:** lá có thể ở trạng thái "VMA có nhưng chưa có khung" (S2 đã chừa); `Space_Fault(va, kind)` là điểm vào duy nhất của lỗi trang, bản đầu trả `SP_E_FAULT`.
- **Trang lớn cho user** (2 MiB): thêm cờ trong `MmArch_SetLeaf`, VMA không đổi.
- **ASID/PCID:** `Space_Activate` là chỗ duy nhất biết nạp root; thêm ASID không đổi người gọi.

## 11. Câu hỏi cần chốt trước khi viết mã

| # | Câu hỏi | Đề xuất mặc định |
|---|---|---|
| Q1 | Lưu VMA: mảng đã sắp xếp có trần 256, hay cây? | **Mảng có trần** (đơn giản, kiểm được, 256 VMA đủ cho mọi app hiện tại; vượt trần là `SP_E_LIMIT`). Cây khi thật sự cần. |
| Q2 | Mảng VMA nằm ở đâu khi R3 (`kheap`) chưa có? | **Một khung 4 KiB mỗi Space** từ `mm_frame` (kind KERNEL, tính vào hạn mức): 256 VMA × 16 byte = 4 KiB vừa khít. |
| Q3 | Phần kernel của PML4 mỗi tiến trình: chép entry của gốc mẫu hay chia sẻ tầng PDPT? | **Chép entry cấp cao nhất** từ một gốc mẫu của kernel (đổi mẫu sau khi có tiến trình chạy thì không lan: kernel không thêm entry cấp cao nhất sau boot; có kiểm khi `SPACE_DEBUG`). |
| Q4 | Thứ tự làm với R4/R5: xong R2 hẳn rồi mới R4? | **Có**, nhưng bước 7 (stack thread qua `Space`) làm cùng lúc với đặc tả R4 vì chúng dùng chung guard page. |
| Q5 | Giữ ánh xạ danh tính toàn bộ RAM trong kernel (đường tắt cho CopyFrom/ToUser, bảng trang)? | **Giữ ở bản đầu** (đang dùng, khớp HV), nhưng mọi truy cập khung qua hàm `MmArch_FrameVirt(phys)` để sau này thay bằng ánh xạ có chọn lọc. |

**Rủi ro lớn nhất:** bước 6 (đổi mọi syscall sang `Space_Copy*`) đụng nhiều nơi nhất. Làm từng syscall một, mỗi syscall có test trước/sau; không gộp.
