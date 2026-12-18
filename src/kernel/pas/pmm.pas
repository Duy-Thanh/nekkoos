{
  MODULE: PMM - lớp tương thích mỏng trên mm_frame (R1). Mã mới gọi MmFrame_* trực tiếp (xem docs/design/mm_frame.md);
  unit này chỉ còn giữ chữ ký Pmm_* cũ cho tới khi mọi nơi gọi được chuyển, rồi sẽ bị xoá.
  Hành vi cũ giữ nguyên: trang cấp ra đã xoá 0, thấp trước (DMA32), free khung ngoài RAM/khung RESERVED bị bỏ qua êm.
  Hành vi mới: free khung đã free = lỗi nghiêm trọng (mm_frame fail-stop), thay cho cảnh báo.
}
unit pmm;

{$mode objfpc}
{$h+}
{$inline on}
{$TYPEINFO OFF}

interface

function PMM_GetTotalPages: QWord; cdecl; public name 'PMM_GetTotalPages_Pas';
function PMM_GetFreePages: QWord; cdecl; public name 'PMM_GetFreePages_Pas';

{ Dựng bộ cấp từ bản đồ bộ nhớ dạng EFI_MEMORY_DESCRIPTOR (loại 7 = dùng được). largestFreeStart không còn cần. }
procedure Pmm_Init(mapPtr: PByte; mapSize, descSize, largestFreeStart: QWord);
function Pmm_AllocatePage: Pointer;
function Pmm_AllocatePageBelow4GB: Pointer;
function Pmm_AllocateContiguousPages(count: QWord): Pointer;
procedure Pmm_FreePage(ptr: Pointer);
function Pmm_RefPage(ptr: Pointer): Boolean;
function Pmm_RefCount(ptr: Pointer): Byte;
function Pmm_DebugOn: Boolean;
function Pmm_FrameIsFree(ptr: Pointer): Boolean;

implementation

uses mm_frame, mm_platform;

var
  LegacyIgnored: QWord = 0;   { free/ref của khung ngoài RAM hoặc RESERVED bị bỏ qua (tạm thời, xem spec §7) }

var
  LimitPages: QWord = 0;     { trang cao nhất mô tả trong bản đồ (kể cả MMIO), như PMM cũ }

const
  MAX_DESC = 512;
var
  Regions: array[0..MAX_DESC * 3 - 1] of QWord;

function PMM_GetTotalPages: QWord; cdecl;
begin
  PMM_GetTotalPages := LimitPages;
end;

function PMM_GetFreePages: QWord; cdecl;
begin
  PMM_GetFreePages := MmFrame_FreeCount;
end;

procedure Pmm_Init(mapPtr: PByte; mapSize, descSize, largestFreeStart: QWord);
const
  EFI_CONVENTIONAL = 7;
  EFI_MMIO = 11;
  EFI_MMIO_PORT = 12;
  MAX_PHYS = QWord($100000000000);
  U64_MAX = QWord($FFFFFFFFFFFFFFFF);
var
  numEntries, i, nPages, startAddr, top, maxTop: QWord;
  n: Cardinal;
  descPtr: PByte;
  t: Cardinal;
  pinned: array[0..3] of QWord;
begin
  if (descSize = 0) or (mapSize < descSize) then Exit;
  numEntries := mapSize div descSize;
  maxTop := 0;
  n := 0;
  for i := 0 to numEntries - 1 do
  begin
    descPtr := mapPtr + i * descSize;
    t := PCardinal(descPtr)^;
    startAddr := PQWord(descPtr + 8)^;
    nPages := PQWord(descPtr + 24)^;
    if nPages > (U64_MAX - startAddr) div 4096 then Continue;
    top := startAddr + nPages * 4096;
    if top > maxTop then maxTop := top;
    if (t = EFI_MMIO) or (t = EFI_MMIO_PORT) or (nPages = 0) or (n >= MAX_DESC) then Continue;
    Regions[n * 3] := startAddr;
    Regions[n * 3 + 1] := nPages;
    if t = EFI_CONVENTIONAL then Regions[n * 3 + 2] := MMR_USABLE else Regions[n * 3 + 2] := MMR_RESERVED;
    Inc(n);
  end;
  if maxTop > MAX_PHYS then maxTop := MAX_PHYS;
  LimitPages := maxTop div 4096;
  { Trang 0 (bẫy null), trang 8-9 (trampoline SMP và hộp thư) không bao giờ được cấp. }
  pinned[0] := 0; pinned[1] := 1; pinned[2] := 8; pinned[3] := 2;
  MmFrame_Init(@Regions, n, @pinned, 2);
end;

function AllocLow(count: QWord): QWord;
begin
  { Thấp trước như PMM cũ: ưu tiên DMA32, hết mới sang vùng cao. }
  AllocLow := MmFrame_Alloc(count, MMF_DMA32 or MMF_ZERO or MMF_KERNEL, MMK_KERNEL, 0);
  if AllocLow = 0 then
    AllocLow := MmFrame_Alloc(count, MMF_ZERO or MMF_KERNEL, MMK_KERNEL, 0);
end;

function Pmm_AllocatePage: Pointer;
begin
  Pmm_AllocatePage := Pointer(AllocLow(1));
end;

function Pmm_AllocatePageBelow4GB: Pointer;
begin
  Pmm_AllocatePageBelow4GB := Pointer(MmFrame_Alloc(1, MMF_DMA32 or MMF_ZERO or MMF_KERNEL, MMK_KERNEL, 0));
end;

function Pmm_AllocateContiguousPages(count: QWord): Pointer;
begin
  Pmm_AllocateContiguousPages := Pointer(AllocLow(count));
end;

procedure Pmm_FreePage(ptr: Pointer);
var
  r, o: Cardinal;
  k: Byte;
  rc: Integer;
begin
  rc := MmFrame_Info(QWord(ptr), r, k, o);
  { Khung ngoài RAM hoặc RESERVED (thanh ghi thiết bị, firmware, ảnh kernel): tiến trình có thể map rồi "free" khi chết. Bỏ qua. }
  if (rc = MM_E_BADADDR) or (rc = MM_E_RESERVED) then
  begin
    Inc(LegacyIgnored);
    if LegacyIgnored <= 16 then
    begin
      MmPlat_Log('pmm: ignored free of non-RAM/reserved frame '); MmPlat_LogHex(QWord(ptr)); MmPlat_Log(#10);
    end;
    Exit;
  end;
  MmFrame_Free(QWord(ptr));
end;

function Pmm_RefPage(ptr: Pointer): Boolean;
var
  r, o: Cardinal;
  k: Byte;
  rc: Integer;
begin
  rc := MmFrame_Info(QWord(ptr), r, k, o);
  if (rc = MM_E_BADADDR) or (rc = MM_E_RESERVED) then begin Pmm_RefPage := True; Exit; end;
  Pmm_RefPage := MmFrame_Ref(QWord(ptr)) = MM_OK;
end;

function Pmm_RefCount(ptr: Pointer): Byte;
var
  r, o: Cardinal;
  k: Byte;
begin
  if MmFrame_Info(QWord(ptr), r, k, o) <> MM_OK then begin Pmm_RefCount := 0; Exit; end;
  if r > 255 then Pmm_RefCount := 255 else Pmm_RefCount := Byte(r);
end;

function Pmm_DebugOn: Boolean;
begin
  Pmm_DebugOn := MmFrame_DebugOn;
end;

function Pmm_FrameIsFree(ptr: Pointer): Boolean;
begin
  Pmm_FrameIsFree := MmFrame_IsFree(QWord(ptr));
end;

end.
