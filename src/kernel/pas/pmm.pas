{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: PMM - Physical Memory Manager bitmap allocator (Pascal Implementation)
  PURPOSE: Pure, architecture-independent bitmap allocation algorithm ported
           from src/PMM.cs. Firmware/boot-protocol specific memory-map
           parsing (UEFI EFI_MEMORY_DESCRIPTOR walking) stays in Kernel-side
           C# (src/PMM.cs Init()) since that belongs to the boot-glue layer,
           not the CPU architecture layer - this module only owns the
           bitmap search/mark/clear algorithm, so it works unmodified on
           any future architecture as long as "physical page index" is a
           valid concept there.
  =========================================================================
}

unit pmm;

{$mode objfpc}
{$h+}
{$inline on}

interface

const
  PMM_INVALID_INDEX: QWord = QWord($FFFFFFFFFFFFFFFF);

{ [STATE] Được Init() bên C# gọi để đăng ký bitmap + kích thước bộ nhớ vật lý }
procedure PMM_SetState(aBitmap: PByte; aTotalPages: QWord; aBitmapSize: QWord; aFreePages: QWord); cdecl; public name 'PMM_SetState_Pas';
procedure PMM_SetFreePages(aFreePages: QWord); cdecl; public name 'PMM_SetFreePages_Pas';

{ [BITMAP OPS] Dùng nội bộ trong Init() để đánh dấu vùng nhớ free/reserved }
procedure PMM_SetBit(index: QWord); cdecl; public name 'PMM_SetBit_Pas';
procedure PMM_ClearBit(index: QWord); cdecl; public name 'PMM_ClearBit_Pas';
function PMM_TestBit(index: QWord): Byte; cdecl; public name 'PMM_TestBit_Pas';

{ [QUERIES] }
function PMM_GetTotalPages: QWord; cdecl; public name 'PMM_GetTotalPages_Pas';
function PMM_GetFreePages: QWord; cdecl; public name 'PMM_GetFreePages_Pas';

{ [ALLOCATOR CORE] Không tự khóa (locking do C# Spinlock đảm nhiệm bên ngoài).
  Trả về PMM_INVALID_INDEX nếu thất bại. }
function PMM_AllocatePageIndex: QWord; cdecl; public name 'PMM_AllocatePageIndex_Pas';
function PMM_AllocatePageBelow4GBIndex: QWord; cdecl; public name 'PMM_AllocatePageBelow4GBIndex_Pas';
function PMM_AllocateContiguousIndex(count: QWord): QWord; cdecl; public name 'PMM_AllocateContiguousIndex_Pas';

{ [FREE] Trả về: 0 = no-op (trang bảo vệ / ngoài phạm vi), 1 = free thành công,
  2 = double-free / trang chưa được cấp phát (caller sẽ in cảnh báo). }
function PMM_FreePageByIndex(index: QWord): Byte; cdecl; public name 'PMM_FreePageByIndex_Pas';

{ [HIGH-LEVEL API] Bọc các primitive index ở trên bằng spinlock + zero-fill
  và trả về con trỏ thật. Đây là API mà code kernel dùng (thay cho PMM.cs).
  Zero-fill nằm NGOÀI khoá để không giữ lock trong lúc memset 4 KiB. }

{ Build the page bitmap from the UEFI memory map. The bitmap lives at
  largestFreeStart (the biggest free region); only EfiConventionalMemory
  (type 7) is handed out. Pages 0 and 8-9 stay reserved: page 0 is the null
  trap and 8-9 hold the SMP trampoline and its mailboxes. }
procedure Pmm_Init(mapPtr: PByte; mapSize, descSize, largestFreeStart: QWord);

function Pmm_AllocatePage: Pointer;
function Pmm_AllocatePageBelow4GB: Pointer;
function Pmm_AllocateContiguousPages(count: QWord): Pointer;
{ Drop one owner of the page. Pages are reference counted: Pmm_Allocate* hand
  out a page with one owner, Pmm_RefPage adds another (a second address space
  mapping the same frame), and the page returns to the allocator only when the
  last owner lets go. Freeing a page nobody owns is ignored if it is reserved
  memory (device registers, firmware, the kernel image: pages the allocator
  never handed out, which processes can still map and later "free" when they
  die) and reported if it is already free (double free). }
procedure Pmm_FreePage(ptr: Pointer);

{ Add one owner. False when the count is saturated (255). Reserved pages need
  no counting and always succeed. }
function Pmm_RefPage(ptr: Pointer): Boolean;

{ Current owner count (0 for a free or reserved page); for tests and checks. }
function Pmm_RefCount(ptr: Pointer): Byte;

{ Debug checks (PMM_DEBUG in pmm.pas). When on, a frame that goes back to the
  allocator is filled with $DE and checked again when it is handed out, so a
  write through a stale mapping or pointer is reported; the audit in vmm.pas
  also uses Pmm_FrameIsFree to find mappings of frames nobody owns. }
function Pmm_DebugOn: Boolean;
{ True when the frame is in the free pool (not allocated, not reserved). }
function Pmm_FrameIsFree(ptr: Pointer): Boolean;

implementation

uses spinlock, libc, kstring, terminal;

var
  Bitmap: PByte = nil;
  TotalPages: QWord = 0;
  FreePages: QWord = 0;
  BitmapSize: QWord = 0;
  LastUsedIndex: QWord = 0;
  { One byte per page: number of owners (0 = free or reserved). Lives right
    after the bitmap. }
  Refs: PByte = nil;
  { One byte per page after the counts: 1 while a freed frame holds the debug
    poison pattern, so the next allocation can verify it. }
  Poison: PByte = nil;

const
  { Turn the frame poisoning and mapping audits off by setting this False.
    They cost a 4 KiB fill per freed frame and a compare per allocation. }
  PMM_DEBUG = True;
  POISON_BYTE = $DE;

procedure PMM_SetState(aBitmap: PByte; aTotalPages: QWord; aBitmapSize: QWord; aFreePages: QWord); cdecl;
begin
  Bitmap := aBitmap;
  TotalPages := aTotalPages;
  BitmapSize := aBitmapSize;
  FreePages := aFreePages;
  LastUsedIndex := 0;
end;

procedure PMM_SetFreePages(aFreePages: QWord); cdecl;
begin
  FreePages := aFreePages;
end;

procedure PMM_SetBit(index: QWord); cdecl;
var
  byteIndex: QWord;
begin
  if index >= TotalPages then Exit;
  if Bitmap = nil then Exit;
  byteIndex := index div 8;
  if byteIndex >= BitmapSize then Exit;
  Bitmap[byteIndex] := Bitmap[byteIndex] or (Byte(1) shl (index mod 8));
end;

procedure PMM_ClearBit(index: QWord); cdecl;
var
  byteIndex: QWord;
begin
  if index >= TotalPages then Exit;
  if Bitmap = nil then Exit;
  byteIndex := index div 8;
  if byteIndex >= BitmapSize then Exit;
  Bitmap[byteIndex] := Bitmap[byteIndex] and not (Byte(1) shl (index mod 8));
end;

function PMM_TestBit(index: QWord): Byte; cdecl;
var
  byteIndex: QWord;
begin
  PMM_TestBit := 0;
  if index >= TotalPages then Exit;
  if Bitmap = nil then Exit;
  byteIndex := index div 8;
  if byteIndex >= BitmapSize then Exit;
  if (Bitmap[byteIndex] and (Byte(1) shl (index mod 8))) <> 0 then
    PMM_TestBit := 1;
end;

function PMM_GetTotalPages: QWord; cdecl;
begin
  PMM_GetTotalPages := TotalPages;
end;

function PMM_GetFreePages: QWord; cdecl;
begin
  PMM_GetFreePages := FreePages;
end;

{ [OPTIMIZATION] Next-Fit: quét từ LastUsedIndex đến cuối, rồi vòng lại từ 0 }
function PMM_AllocatePageIndex: QWord; cdecl;
var
  i: QWord;
begin
  PMM_AllocatePageIndex := PMM_INVALID_INDEX;
  if TotalPages = 0 then Exit;

  { Lượt 1: từ LastUsedIndex đến cuối }
  for i := LastUsedIndex to TotalPages - 1 do
  begin
    if PMM_TestBit(i) = 0 then
    begin
      PMM_SetBit(i);
      Dec(FreePages);
      LastUsedIndex := i;
      PMM_AllocatePageIndex := i;
      Exit;
    end;
  end;

  { Lượt 2: từ đầu đến LastUsedIndex (tránh QWord underflow khi LastUsedIndex=0) }
  if LastUsedIndex > 0 then
  begin
    for i := 0 to LastUsedIndex - 1 do
    begin
      if PMM_TestBit(i) = 0 then
      begin
        PMM_SetBit(i);
        Dec(FreePages);
        LastUsedIndex := i;
        PMM_AllocatePageIndex := i;
        Exit;
      end;
    end;
  end;
end;

{ [MEMORY CONSTRAINT] Cấp phát trang dưới 4GB cho SMP Trampoline (Protected Mode) }
function PMM_AllocatePageBelow4GBIndex: QWord; cdecl;
var
  maxPage, i: QWord;
begin
  PMM_AllocatePageBelow4GBIndex := PMM_INVALID_INDEX;

  maxPage := TotalPages;
  if maxPage > 1048576 then maxPage := 1048576; { 4GB / 4096 }
  if maxPage <= 10 then Exit;

  for i := 10 to maxPage - 1 do { Skip pages 0-9 (protected) }
  begin
    if PMM_TestBit(i) = 0 then
    begin
      PMM_SetBit(i);
      Dec(FreePages);
      PMM_AllocatePageBelow4GBIndex := i;
      Exit;
    end;
  end;
end;

{ [BƠM VIAGRA] Cấp phát count trang liền kề, không bao giờ chạm 16MB đầu tiên
  (Vùng Đất Cấm), tuyệt đối không fallback về page 0. }
function PMM_AllocateContiguousIndex(count: QWord): QWord; cdecl;
var
  i, j, startPage, consecutiveFree, searchStart: QWord;
begin
  PMM_AllocateContiguousIndex := PMM_INVALID_INDEX;
  if count = 0 then Exit;
  if count > 1024 * 1024 then Exit; { Giới hạn 4GB liền kề }
  if TotalPages = 0 then Exit;

  if LastUsedIndex > 4096 then searchStart := LastUsedIndex else searchStart := 4096;

  { [VÒNG QUÉT CHÍNH] Tiến lên đỉnh RAM }
  consecutiveFree := 0;
  startPage := 0;
  if searchStart < TotalPages then
  begin
    for i := searchStart to TotalPages - 1 do
    begin
      if PMM_TestBit(i) = 0 then
      begin
        if consecutiveFree = 0 then startPage := i;

        if consecutiveFree < PMM_INVALID_INDEX - count then
          Inc(consecutiveFree)
        else
        begin
          consecutiveFree := 0;
          Continue;
        end;

        if consecutiveFree = count then
        begin
          for j := startPage to startPage + count - 1 do
          begin
            if j < TotalPages then
            begin
              PMM_SetBit(j);
              Dec(FreePages);
            end;
          end;
          LastUsedIndex := startPage + count;
          PMM_AllocateContiguousIndex := startPage;
          Exit;
        end;
      end
      else consecutiveFree := 0;
    end;
  end;

  { [VÒNG QUÉT LẦN 2] Từ mốc 16MB (page 4096) đến searchStart - không bao giờ
    quét ngược về page 0. }
  if searchStart > 4096 then
  begin
    consecutiveFree := 0;
    for i := 4096 to searchStart - 1 do
    begin
      if PMM_TestBit(i) = 0 then
      begin
        if consecutiveFree = 0 then startPage := i;

        if consecutiveFree < PMM_INVALID_INDEX - count then
          Inc(consecutiveFree)
        else
        begin
          consecutiveFree := 0;
          Continue;
        end;

        if consecutiveFree = count then
        begin
          for j := startPage to startPage + count - 1 do
          begin
            if j < TotalPages then
            begin
              PMM_SetBit(j);
              Dec(FreePages);
            end;
          end;
          LastUsedIndex := startPage + count;
          PMM_AllocateContiguousIndex := startPage;
          Exit;
        end;
      end
      else consecutiveFree := 0;
    end;
  end;
end;

{ [THIẾT QUÂN LUẬT] Thu hồi 1 trang vật lý. Pages 0-9 (BIOS IVT + SMP
  Trampoline) không bao giờ được free. }
function PMM_FreePageByIndex(index: QWord): Byte; cdecl;
const
  minProtectedPage: QWord = 0;
  maxProtectedPage: QWord = 9;
begin
  PMM_FreePageByIndex := 0; { no-op mặc định }

  if (index >= minProtectedPage) and (index <= maxProtectedPage) then Exit;
  if index >= TotalPages then Exit;

  if PMM_TestBit(index) = 0 then
  begin
    PMM_FreePageByIndex := 2; { double-free / chưa cấp phát }
    Exit;
  end;

  PMM_ClearBit(index);
  Inc(FreePages);
  if FreePages > TotalPages then FreePages := TotalPages; { Sanity clamp }

  if index < LastUsedIndex then LastUsedIndex := index;

  PMM_FreePageByIndex := 1;
end;

{ ═══════════════════════════════════════════════════════════════════════
  HIGH-LEVEL API
  ═══════════════════════════════════════════════════════════════════════ }

var
  { Serialises bitmap mutation across cores. The lock word itself lives in
    .bss-like data, so it is safe to use from the very first allocation
    (KernelMain resets it before any other subsystem runs). }
  PmmLock: Cardinal = 0;

{ A freshly allocated frame must still hold the poison it was freed with. The
  caller owns the frame, so nobody else touches it while we look. }
procedure CheckPoison(index: QWord);
var
  i: QWord;
  p: PByte;
begin
  if (not PMM_DEBUG) or (Poison = nil) or (Poison[index] = 0) then Exit;
  Poison[index] := 0;
  p := PByte(index * 4096);
  for i := 0 to 4095 do
    if p[i] <> POISON_BYTE then
    begin
      Terminal_SetColor_Pas($00FF0000);
      Terminal_Print_Pas(W('[!] PMM: a freed frame was written to: frame '));
      Terminal_PrintHex_Pas(index * 4096);
      Terminal_Print_Pas(W(' offset '));
      Terminal_PrintHex_Pas(i);
      Terminal_Print_Pas(W(#13#10));
      Exit;
    end;
end;

function Pmm_DebugOn: Boolean;
begin
  Pmm_DebugOn := PMM_DEBUG and (Poison <> nil);
end;

function Pmm_FrameIsFree(ptr: Pointer): Boolean;
var
  index: QWord;
begin
  index := QWord(ptr) div 4096;
  Pmm_FrameIsFree := (index < TotalPages) and (PMM_TestBit(index) = 0);
end;

function Pmm_AllocatePage: Pointer;
var
  irq: Byte;
  index: QWord;
begin
  irq := Spinlock_AcquireSafe_Pas(@PmmLock);
  index := PMM_AllocatePageIndex;
  if (index <> PMM_INVALID_INDEX) and (Refs <> nil) then Refs[index] := 1;
  Spinlock_ReleaseSafe_Pas(@PmmLock, irq);

  if index = PMM_INVALID_INDEX then
  begin
    Pmm_AllocatePage := nil;
    Exit;
  end;

  CheckPoison(index);
  Pmm_AllocatePage := Pointer(index * 4096);
  { Zero outside the lock: a 4 KiB memset must not hold the allocator. }
  MemSet(Pmm_AllocatePage, 0, 4096);
end;

{ [MEMORY CONSTRAINT] SMP trampoline runs in Protected Mode, where CR3 is
  effectively 32-bit. If the PML4 lives above 4 GiB the trampoline truncates
  the address and jumps to garbage, so the allocation must stay under 4 GiB. }
function Pmm_AllocatePageBelow4GB: Pointer;
var
  irq: Byte;
  index: QWord;
begin
  irq := Spinlock_AcquireSafe_Pas(@PmmLock);
  index := PMM_AllocatePageBelow4GBIndex;
  if (index <> PMM_INVALID_INDEX) and (Refs <> nil) then Refs[index] := 1;
  Spinlock_ReleaseSafe_Pas(@PmmLock, irq);

  if index = PMM_INVALID_INDEX then
  begin
    Pmm_AllocatePageBelow4GB := nil;
    Exit;
  end;

  CheckPoison(index);
  Pmm_AllocatePageBelow4GB := Pointer(index * 4096);
  MemSet(Pmm_AllocatePageBelow4GB, 0, 4096);
end;

{ Contiguous allocation for large blocks (framebuffer, TSS). Never falls
  back to address 0 - returning nil must be handled by the caller, and
  handing back the null page would fault the kernel instantly. }
function Pmm_AllocateContiguousPages(count: QWord): Pointer;
const
  UIntMax: QWord = $FFFFFFFF;
var
  irq: Byte;
  index: QWord;
  result_: Pointer;
  remaining: QWord;
  chunk: Cardinal;
  cursor: PByte;
begin
  if count = 0 then
  begin
    Pmm_AllocateContiguousPages := nil;
    Exit;
  end;

  irq := Spinlock_AcquireSafe_Pas(@PmmLock);
  index := PMM_AllocateContiguousIndex(count);
  if (index <> PMM_INVALID_INDEX) and (Refs <> nil) then
    for remaining := 0 to count - 1 do Refs[index + remaining] := 1;
  Spinlock_ReleaseSafe_Pas(@PmmLock, irq);

  if index = PMM_INVALID_INDEX then
  begin
    Pmm_AllocateContiguousPages := nil;
    Exit;
  end;

  for remaining := 0 to count - 1 do CheckPoison(index + remaining);
  result_ := Pointer(index * 4096);

  { Zero in bounded chunks: (count * 4096) can exceed 32 bits on very large
    reservations, and MemSet's length is a Cardinal. The cursor advances as a
    byte pointer so the arithmetic cannot overflow a QWord. }
  remaining := count * 4096;
  cursor := PByte(result_);
  while remaining > 0 do
  begin
    if remaining > UIntMax then chunk := Cardinal(UIntMax)
    else chunk := Cardinal(remaining);
    MemSet(Pointer(cursor), 0, chunk);
    Inc(cursor, chunk);
    Dec(remaining, QWord(chunk));
  end;

  Pmm_AllocateContiguousPages := Pointer(index * 4096);
end;

procedure Pmm_FreePage(ptr: Pointer);
var
  irq: Byte;
  addr: QWord;
  index: QWord;
  status: Byte;
  doubleFree: Boolean;
begin
  if ptr = nil then Exit;

  addr := QWord(PByte(ptr));

  { Only page-aligned addresses are page descriptors. }
  if (addr mod 4096) <> 0 then Exit;

  index := addr div 4096;
  doubleFree := False;

  irq := Spinlock_AcquireSafe_Pas(@PmmLock);
  if (Refs <> nil) and (index < TotalPages) then
  begin
    if Refs[index] > 1 then
      Dec(Refs[index])                      { another owner remains }
    else if Refs[index] = 1 then
    begin
      Refs[index] := 0;
      { Poison before the frame becomes allocatable: after the bitmap bit is
        cleared another core could already own it. }
      if PMM_DEBUG and (Poison <> nil) and (index > 9) then
      begin
        MemSet(Pointer(index * 4096), POISON_BYTE, 4096);
        Poison[index] := 1;
      end;
      PMM_FreePageByIndex(index);
    end
    else if PMM_TestBit(index) = 0 then
      doubleFree := True                    { already free }
    { else: reserved memory the allocator never handed out: not ours to free }
  end
  else
  begin
    status := PMM_FreePageByIndex(index);
    doubleFree := status = 2;
  end;
  Spinlock_ReleaseSafe_Pas(@PmmLock, irq);

  if doubleFree then
  begin
    Terminal_SetColor_Pas($00FF0000);
    Terminal_Print_Pas(W('[!] PMM WARNING: Attempt to free unallocated page!'#13#10));
  end;
end;

function Pmm_RefPage(ptr: Pointer): Boolean;
var
  irq: Byte;
  index: QWord;
begin
  Pmm_RefPage := False;
  if (ptr = nil) or ((QWord(ptr) mod 4096) <> 0) then Exit;
  index := QWord(ptr) div 4096;
  if (Refs = nil) or (index >= TotalPages) then Exit;
  irq := Spinlock_AcquireSafe_Pas(@PmmLock);
  if Refs[index] = 0 then
    Pmm_RefPage := PMM_TestBit(index) = 1      { reserved: nothing to count }
  else if Refs[index] < 255 then
  begin
    Inc(Refs[index]);
    Pmm_RefPage := True;
  end;
  Spinlock_ReleaseSafe_Pas(@PmmLock, irq);
end;

function Pmm_RefCount(ptr: Pointer): Byte;
begin
  Pmm_RefCount := 0;
  if (Refs <> nil) and (QWord(ptr) div 4096 < TotalPages) then
    Pmm_RefCount := Refs[QWord(ptr) div 4096];
end;

procedure Pmm_Init(mapPtr: PByte; mapSize, descSize, largestFreeStart: QWord);
const
  EFI_CONVENTIONAL = 7;
  MAX_PHYS = QWord($100000000000);         { 256 TiB }
  U64_MAX = QWord($FFFFFFFFFFFFFFFF);
var
  refsOffset, numEntries, i, j, maxPhysicalAddress, topAddress, totalPg, bitmapBytes: QWord;
  bitmapPtr: PByte;
  descPtr: PByte;
  startPage, nPages, freePg, bitmapPages, bitmapStartPage: QWord;
  descType: Cardinal;
begin
  { EFI_MEMORY_DESCRIPTOR: Type u32 @0, PhysicalStart @8, NumberOfPages @24. }
  if (descSize = 0) or (mapSize < descSize) then Exit;
  numEntries := mapSize div descSize;

  maxPhysicalAddress := 0;
  for i := 0 to numEntries - 1 do
  begin
    descPtr := mapPtr + i * descSize;
    nPages := PQWord(descPtr + 24)^;
    startPage := PQWord(descPtr + 8)^;
    if nPages > (U64_MAX - startPage) div 4096 then Continue;
    topAddress := startPage + nPages * 4096;
    if topAddress > maxPhysicalAddress then maxPhysicalAddress := topAddress;
  end;

  if maxPhysicalAddress > MAX_PHYS then maxPhysicalAddress := MAX_PHYS;

  totalPg := maxPhysicalAddress div 4096;
  bitmapBytes := (totalPg + 7) div 8;
  if bitmapBytes > U64_MAX div 4096 then bitmapBytes := U64_MAX div 4096;
  if bitmapBytes = 0 then bitmapBytes := 1;

  bitmapPtr := PByte(largestFreeStart);
  { The reference counts follow the bitmap: one byte per page, 8-aligned. }
  refsOffset := (bitmapBytes + 7) and not QWord(7);
  if largestFreeStart + refsOffset + 2 * totalPg > maxPhysicalAddress then Exit;
  for i := 0 to 2 * totalPg - 1 do PByte(largestFreeStart + refsOffset)[i] := 0;

  { Everything starts as used; free regions are cleared below. }
  for i := 0 to bitmapBytes - 1 do bitmapPtr[i] := $FF;

  PMM_SetState(bitmapPtr, totalPg, bitmapBytes, 0);
  Refs := PByte(largestFreeStart + refsOffset);
  Poison := PByte(largestFreeStart + refsOffset + totalPg);

  freePg := 0;
  for i := 0 to numEntries - 1 do
  begin
    descPtr := mapPtr + i * descSize;
    descType := PCardinal(descPtr)^;
    if descType <> EFI_CONVENTIONAL then Continue;

    startPage := PQWord(descPtr + 8)^ div 4096;
    nPages := PQWord(descPtr + 24)^;
    if nPages > U64_MAX - startPage then nPages := U64_MAX - startPage;

    j := 0;
    while j < nPages do
    begin
      if startPage + j < totalPg then PMM_ClearBit(startPage + j);
      Inc(j);
    end;
    Inc(freePg, nPages);
  end;

  { The bitmap itself occupies pages inside the region it describes. }
  bitmapPages := (refsOffset + 2 * totalPg + 4095) div 4096;   { bitmap + counts + poison flags }
  bitmapStartPage := largestFreeStart div 4096;
  for i := 0 to bitmapPages - 1 do
    if bitmapStartPage + i < totalPg then
    begin
      PMM_SetBit(bitmapStartPage + i);
      Dec(freePg);
    end;

  { Null page, and the SMP trampoline (page 8) and mailboxes (page 9). }
  if PMM_TestBit(0) = 0 then begin PMM_SetBit(0); Dec(freePg); end;
  if PMM_TestBit(8) = 0 then begin PMM_SetBit(8); Dec(freePg); end;
  if PMM_TestBit(9) = 0 then begin PMM_SetBit(9); Dec(freePg); end;

  PMM_SetFreePages(freePg);
end;

end.
