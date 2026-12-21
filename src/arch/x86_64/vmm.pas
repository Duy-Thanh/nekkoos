{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: vmm - 4-level paging manager.
  PORTED FROM: src/arch/x86_64/VMM.cs (deleted).

  x86_64 ONLY. Everything here is x86 paging-structure specific; a new
  architecture needs a twin unit exposing the same Vmm_* API (ARM64 four
  level, RISC-V Sv39/Sv48) plus its own page-size constants.

  THREAT MODEL: this code walks and rewrites page tables using addresses that
  may come from untrusted user input (syscall 12/101), so every derived
  pointer is bounds-checked against the physical memory limit before it is
  dereferenced, and every intermediate table is allocated from the PMM and
  validated after allocation. Skipping those checks reintroduces CVE-2026-006.
  =========================================================================
}

unit vmm;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}
{$ASMMODE Intel}

interface

const
  PAGE_SIZE = 4096;

  { Bits 12..51 carry the physical frame. Bit 63 (NX) and the flag bits are
    stripped, so no flag ever leaks into an address. }
  PHYS_ADDR_MASK = QWord($000FFFFFFFFFF000);

{ True when the address has the canonical sign-extension, i.e. bits 63:48 are
  all zero or all one. Non-canonical addresses fault on use. }
function Vmm_IsCanonical(addr: QWord): Boolean;

procedure Vmm_Init;
procedure Vmm_MapHugePage(physAddr, virtAddr: QWord);
procedure Vmm_MapPage(physAddr, virtAddr, flags: QWord);
procedure Vmm_MapPageIn(physAddr, virtAddr, flags: QWord; pml4Dir: Pointer);
procedure Vmm_DestroyUserSpace(pml4Phys: QWord);
{ Clear the 4 KiB leaf for `virtAddr` in `pml4Dir` and return the frame it mapped
  (0 when nothing was mapped). The caller owns the frame's reference. }
function Vmm_UnmapPageIn(virtAddr: QWord; pml4Dir: Pointer): QWord;

{ Raw table entries on the way to `va` in the space `pml4Phys` (0 once a level
  is missing); for fault reports. }
procedure Vmm_Walk(pml4Phys, va: QWord; out e4, e3, e2, e1: QWord);
{ Debug audit (see Pmm_DebugOn): report every user mapping in the space that
  points at a frame the allocator considers free. Returns how many. `who` is
  only printed (the owning thread id). }
function Vmm_AuditSpace(pml4Phys: QWord; who: Cardinal): Cardinal;

{ --- Giao diện cho mm_arch (R2): mọi hàm trả lỗi tường minh, không im lặng --- }
const
  VMM_OK = 0;
  VMM_E_NOMEM = -1;
  VMM_E_RANGE = -2;     { địa chỉ/khung sai, hoặc đường đi gặp trang lớn / entry dùng chung với kernel }
{ Cấp gốc mới: chép các entry cấp cao nhất của kernel. }
function  Vmm_NewRoot(var root: QWord): Integer;
{ Đặt (hoặc thay) lá 4 KiB. flags = bit PTE đầy đủ (kể cả NX). newTables = số bảng trung gian vừa cấp (kể cả khi lỗi). }
function  Vmm_SetLeaf(root, va, phys, flags: QWord; var newTables: Cardinal): Integer;
function  Vmm_GetLeaf(root, va: QWord; var phys, flags: QWord): Boolean;
{ Giải phóng mọi bảng trung gian của nửa user rồi cả gốc; KHÔNG đụng khung lá. }
procedure Vmm_FreeUserTables(root: QWord);
function  Vmm_CountUserLeaves(root: QWord): QWord;

function  Vmm_GetPml4: Pointer;
function  Vmm_ReadCr3: QWord;
procedure Vmm_LoadPml4(pml4: Pointer);
procedure Vmm_FlushTlb(virtualAddress: Pointer);
procedure Vmm_FlushTlbAll;

implementation

uses libc, pmm, spinlock, terminal, kstring, io, kstate;

{ --- Hardware / HAL entry points --- }
procedure Arch_FlushTLB; cdecl; external name 'Arch_FlushTLB';
procedure Arch_LoadPageTable(physAddr: QWord); cdecl; external name 'Arch_LoadPageTable';
function  Arch_ReadPageTable: QWord; cdecl; external name 'Arch_ReadPageTable';
procedure Arch_EnableNX; cdecl; external name 'Arch_EnableNX';

{ A PTE/PDPT/PD/PML4E with the Present bit and the user bit set. }
const
  ENTRY_PRESENT      = QWord(1);
  ENTRY_USER         = QWord(4);   { U/S bit }
  ENTRY_WRITABLE     = QWord(2);
  ENTRY_TABLE        = QWord(7);   { P|W|U on every intermediate level }
  ENTRY_HUGE         = QWord($80);   { PS bit, only valid in PD/PDPT entries }

  { x86-64 2 MiB huge page. }
  HUGE_PAGE_SIZE     = QWord(2097152);
  HUGE_ADDR_MASK     = QWord($1FFFFF);

var
  { Root of the kernel address space. Must live below 4 GiB: the SMP
    trampoline runs in 32-bit protected mode and would truncate a CR3 with
    a high PML4, leaving the APs pointing at garbage. }
  Vmm_Pml4: PQWord = nil;
  Vmm_Pml4Phys: QWord = 0;

  Vmm_Lock: Cardinal = 0;

function Vmm_GetPml4: Pointer;
begin
  Vmm_GetPml4 := Pointer(Vmm_Pml4);
end;

function Vmm_ReadCr3: QWord;
begin
  Vmm_ReadCr3 := Arch_ReadPageTable;
end;

procedure Vmm_LoadPml4(pml4: Pointer);
begin
  Arch_LoadPageTable(QWord(pml4));
end;

procedure Vmm_FlushTlb(virtualAddress: Pointer);
begin
  { INVLPG on the specific address: cheaper than a full CR3 reload, which
    would also evict every other core's TLB entries. }
  asm
    mov rax, virtualAddress
    invlpg [rax]
  end;
end;

procedure Vmm_FlushTlbAll;
begin
  Arch_FlushTLB;
end;

function Vmm_IsCanonical(addr: QWord): Boolean;
begin
  { Bits 63:48 must be all zero or all one. }
  Vmm_IsCanonical := ((addr shr 48) = 0) or ((addr shr 48) = $FFFF);
end;

{ One past the last usable physical address. Any pointer derived from a page
  table entry is compared against this before dereference. }
function PhysLimit: QWord; inline;
begin
  PhysLimit := Pmm_GetTotalPages * PAGE_SIZE;
end;

{ Allocate a zeroed 512-entry table, or nil on failure. }
function AllocateTable: Pointer; inline;
var
  t: PQWord;
  i: Integer;
begin
  t := PQWord(Pmm_AllocatePage);
  if t = nil then
  begin
    AllocateTable := nil;
    Exit;
  end;
  for i := 0 to 511 do
    t[i] := 0;
  AllocateTable := Pointer(t);
end;

{ Extract the physical address of a table entry and reject it if it points
  outside RAM. Returns nil for a bad entry so callers can bail out. }
function EntryToPtr(entry: QWord): Pointer;
begin
  if (entry and PHYS_ADDR_MASK) = 0 then
  begin
    EntryToPtr := nil;
    Exit;
  end;
  if (entry and PHYS_ADDR_MASK) >= PhysLimit then
  begin
    EntryToPtr := nil;
    Exit;
  end;
  EntryToPtr := Pointer(entry and PHYS_ADDR_MASK);
end;

procedure Vmm_Fatal(const msg: AnsiString); inline;
begin
  Terminal_SetColor_Pas($00FF0000);
  Terminal_Print_Pas(W(msg));
  while true do Io_Hlt;
end;

procedure Vmm_MapHugePage(physAddr, virtAddr: QWord);
var
  irq: Byte;
  pml4Index, pdptIndex, pdIndex: QWord;
  pdpt, pd: Pointer;
  newTable: Pointer;
begin
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);

  if not Vmm_IsCanonical(virtAddr) then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  if physAddr > PhysLimit then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  { Strip the NX and flag bits, then align down to a 2 MiB boundary. }
  physAddr := physAddr and PHYS_ADDR_MASK;
  physAddr := physAddr and (not HUGE_ADDR_MASK);

  pml4Index := (virtAddr shr 39) and $1FF;
  pdptIndex := (virtAddr shr 30) and $1FF;
  pdIndex   := (virtAddr shr 21) and $1FF;

  if (Vmm_Pml4[pml4Index] and ENTRY_PRESENT) = 0 then
  begin
    newTable := AllocateTable;
    if newTable = nil then
    begin
      Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
      Exit;
    end;
    Vmm_Pml4[pml4Index] := QWord(newTable) or ENTRY_TABLE;
  end;

  pdpt := EntryToPtr(Vmm_Pml4[pml4Index]);
  if pdpt = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  if (PQWord(pdpt)[pdptIndex] and ENTRY_PRESENT) = 0 then
  begin
    newTable := AllocateTable;
    if newTable = nil then
    begin
      Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
      Exit;
    end;
    PQWord(pdpt)[pdptIndex] := QWord(newTable) or ENTRY_TABLE;
  end;

  { Một lá 1 GiB đã phủ địa chỉ này: không có bảng con để ghi (ghi vào đó là ghi đè RAM thật). }
  if (PQWord(pdpt)[pdptIndex] and ENTRY_HUGE) <> 0 then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  pd := EntryToPtr(PQWord(pdpt)[pdptIndex]);
  if pd = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  { PS=1 marks this a 2 MiB leaf in a page directory. }
  PQWord(pd)[pdIndex] := physAddr or $87;

  { CVE-2026-006: the TLB can still hold the old mapping, so flush before
    the entry becomes visible to userspace. }
  Vmm_FlushTlb(Pointer(virtAddr));

  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;

procedure Vmm_MapPageIn(physAddr, virtAddr, flags: QWord; pml4Dir: Pointer);
var
  irq: Byte;
  pml4Index, pdptIndex, pdIndex, ptIndex: QWord;
  pdpt, pd, pt: Pointer;
  newTable: Pointer;
  pml4Arr: PQWord;
begin
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);

  if not Vmm_IsCanonical(virtAddr) then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  if physAddr > PhysLimit then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  physAddr := physAddr and PHYS_ADDR_MASK;

  pml4Arr := PQWord(pml4Dir);
  if pml4Arr = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;
  if QWord(pml4Arr) >= PhysLimit then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  pml4Index := (virtAddr shr 39) and $1FF;
  pdptIndex := (virtAddr shr 30) and $1FF;
  pdIndex   := (virtAddr shr 21) and $1FF;
  ptIndex   := (virtAddr shr 12) and $1FF;

  { Walk down, allocating and validating each level. Intermediate entries never
    get the leaf's NX bit: it would apply to everything below them. }
  if (pml4Arr[pml4Index] and ENTRY_PRESENT) = 0 then
  begin
    newTable := AllocateTable;
    if newTable = nil then
    begin
      Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
      Exit;
    end;
    pml4Arr[pml4Index] := QWord(newTable) or (flags and $FFF) or ENTRY_TABLE;
  end;

  pdpt := EntryToPtr(pml4Arr[pml4Index]);
  if pdpt = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  if (PQWord(pdpt)[pdptIndex] and ENTRY_PRESENT) = 0 then
  begin
    newTable := AllocateTable;
    if newTable = nil then
    begin
      Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
      Exit;
    end;
    PQWord(pdpt)[pdptIndex] := QWord(newTable) or (flags and $FFF) or ENTRY_TABLE;
  end;

  pd := EntryToPtr(PQWord(pdpt)[pdptIndex]);
  if pd = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  if (PQWord(pd)[pdIndex] and ENTRY_PRESENT) = 0 then
  begin
    newTable := AllocateTable;
    if newTable = nil then
    begin
      Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
      Exit;
    end;
    PQWord(pd)[pdIndex] := QWord(newTable) or (flags and $FFF) or ENTRY_TABLE;
  end;

  { Lá 2 MiB (PS=1) đã phủ địa chỉ này (vd. ánh xạ đồng nhất của kernel): entry không trỏ tới bảng trang,
    mà là địa chỉ của chính 2 MiB RAM đó. Lỗi cũ: coi nó là bảng rồi ghi PTE vào RAM thật. }
  if ((PQWord(pd)[pdIndex] and ENTRY_PRESENT) <> 0) and ((PQWord(pd)[pdIndex] and ENTRY_HUGE) <> 0) then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  pt := EntryToPtr(PQWord(pd)[pdIndex]);
  if pt = nil then
  begin
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
    Exit;
  end;

  PQWord(pt)[ptIndex] := physAddr or flags or ENTRY_PRESENT;

  { Only the currently loaded address space has a TLB to invalidate. }
  if pml4Arr = PQWord(Vmm_ReadCr3 and PHYS_ADDR_MASK) then
    Vmm_FlushTlb(Pointer(virtAddr));

  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;

function Vmm_UnmapPageIn(virtAddr: QWord; pml4Dir: Pointer): QWord;
var
  irq: Byte;
  e: QWord;
  tbl: PQWord;
begin
  Vmm_UnmapPageIn := 0;
  if (pml4Dir = nil) or (not Vmm_IsCanonical(virtAddr)) or (QWord(pml4Dir) >= PhysLimit) then Exit;
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);
  e := PQWord(pml4Dir)[(virtAddr shr 39) and $1FF];
  tbl := PQWord(EntryToPtr(e));
  if (tbl <> nil) and ((e and ENTRY_PRESENT) <> 0) then
  begin
    e := tbl[(virtAddr shr 30) and $1FF];
    tbl := PQWord(EntryToPtr(e));
    if (tbl <> nil) and ((e and ENTRY_PRESENT) <> 0) and ((e and ENTRY_HUGE) = 0) then
    begin
      e := tbl[(virtAddr shr 21) and $1FF];
      tbl := PQWord(EntryToPtr(e));
      if (tbl <> nil) and ((e and ENTRY_PRESENT) <> 0) and ((e and ENTRY_HUGE) = 0) then
      begin
        e := tbl[(virtAddr shr 12) and $1FF];
        if (e and ENTRY_PRESENT) <> 0 then
        begin
          Vmm_UnmapPageIn := e and PHYS_ADDR_MASK;
          tbl[(virtAddr shr 12) and $1FF] := 0;
          { A process is a single thread, so only the loaded space can hold
            stale translations, and only on this core. }
          if QWord(pml4Dir) = (Vmm_ReadCr3 and PHYS_ADDR_MASK) then
            Vmm_FlushTlb(Pointer(virtAddr));
        end;
      end;
    end;
  end;
  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;

procedure Vmm_MapPage(physAddr, virtAddr, flags: QWord);
begin
  Vmm_MapPageIn(physAddr, virtAddr, flags,
                Pointer(Vmm_ReadCr3 and PHYS_ADDR_MASK));
end;

procedure Vmm_Init;
var
  addr, maxPhysicalRAM: QWord;
  i: Integer;
begin
  Terminal_Print_Pas(W('[*] Building Paging 4-Level (Strict Military Grade)...'#13#10));

  Arch_EnableNX;
  Terminal_Print_Pas(W('[+] Hardware NX-Bit (No-Execute) Engaged!'#13#10));

  { Must be below 4 GiB - see the Vmm_Pml4 comment. }
  Vmm_Pml4 := PQWord(Pmm_AllocatePageBelow4GB);
  if Vmm_Pml4 = nil then
    Vmm_Fatal('[!] VMM FATAL: Cannot allocate PML4 below 4GB!'#13#10);

  Vmm_Pml4Phys := QWord(Pointer(Vmm_Pml4));

  if (Vmm_Pml4Phys and $FFF) <> 0 then
    Vmm_Fatal('[!] VMM FATAL: PML4 is not page aligned!'#13#10);

  for i := 0 to 511 do
    Vmm_Pml4[i] := 0;

  maxPhysicalRAM := PhysLimit;
  if maxPhysicalRAM = 0 then
    Vmm_Fatal('[!] VMM FATAL: Invalid maxPhysicalRAM!'#13#10);

  { Below 2 MiB must be 4 KiB pages, because the SMP trampoline lives at
    0x8000 and the low identity range is walked by the APs. }
  addr := 4096;
  while addr < HUGE_PAGE_SIZE do
  begin
    Vmm_MapPageIn(addr, addr, $03, Pointer(Vmm_Pml4));
    Inc(addr, PAGE_SIZE);
  end;

  { Everything above uses 2 MiB pages. }
  while addr < maxPhysicalRAM do
  begin
    Vmm_MapHugePage(addr, addr);
    Inc(addr, HUGE_PAGE_SIZE);
  end;

  Vmm_LoadPml4(Pointer(Vmm_Pml4));
  Terminal_Print_Pas(W('[+] VMM done! Exact memory space mapped & sealed bulletproof!'#13#10));
end;

{ Free every frame and table reachable from a user PML4. Only 4 KiB leaves
  are reclaimed; a huge page (PS bit set) is skipped because its frames were
  never individually allocated. }
procedure Vmm_DestroyUserSpace(pml4Phys: QWord);
var
  irq: Byte;
  pml4: PQWord;
  pdpt, pd, pt: PQWord;
  i4, i3, i2, i1: Integer;
  entry4, entry3, entry2, entry1, physPage: QWord;
begin
  if (pml4Phys = 0) or (pml4Phys = Vmm_Pml4Phys) then Exit;

  pml4 := PQWord(Pointer(pml4Phys));
  if pml4 = nil then Exit;

  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);

  for i4 := 0 to 255 do
  begin
    entry4 := pml4[i4];

    { Entries shared with the kernel (the low identity range) must survive. }
    if entry4 = Vmm_Pml4[i4] then Continue;

    { Present + writable but not a huge leaf: this points at a real table. }
    if ((entry4 and ENTRY_PRESENT) <> 0) and ((entry4 and ENTRY_USER) <> 0) then
    begin
      if EntryToPtr(entry4) = nil then Continue;
      pdpt := PQWord(EntryToPtr(entry4));

      for i3 := 0 to 511 do
      begin
        entry3 := pdpt[i3];
        if ((entry3 and ENTRY_PRESENT) <> 0) and ((entry3 and ENTRY_USER) <> 0) then
        begin
          if EntryToPtr(entry3) = nil then Continue;
          pd := PQWord(EntryToPtr(entry3));

          for i2 := 0 to 511 do
          begin
            entry2 := pd[i2];
            if ((entry2 and ENTRY_PRESENT) <> 0) and
               ((entry2 and ENTRY_USER) <> 0) and
               ((entry2 and ENTRY_HUGE) = 0) then
            begin
              if EntryToPtr(entry2) = nil then Continue;
              pt := PQWord(EntryToPtr(entry2));

              for i1 := 0 to 511 do
              begin
                entry1 := pt[i1];
                if ((entry1 and ENTRY_PRESENT) <> 0) and
                   ((entry1 and ENTRY_USER) <> 0) then
                begin
                  physPage := entry1 and PHYS_ADDR_MASK;   { drop flags and NX }
                  if (physPage = 0) or (physPage >= PhysLimit) then Continue;
                  { Frames are reference counted (pmm): this drops our share, and
                    reserved memory (device pages, kernel image) is left alone. }
                  Pmm_FreePage(Pointer(physPage));
                end;
              end;

              Pmm_FreePage(Pointer(pt));
            end;
          end;

          Pmm_FreePage(Pointer(pd));
        end;
      end;

      Pmm_FreePage(Pointer(pdpt));
    end;
  end;

  Pmm_FreePage(Pointer(pml4));

  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;


{ ---- R2: giao diện cho mm_arch ---- }
const
  USER_VA_TOP = QWord(1) shl 47;

function Vmm_NewRoot(var root: QWord): Integer;
var r: Pointer; i: Integer;
begin
  root := 0;
  r := Pmm_AllocatePage;
  if r = nil then begin Vmm_NewRoot := VMM_E_NOMEM; Exit; end;
  for i := 0 to 511 do PQWord(r)[i] := Vmm_Pml4[i];
  root := QWord(r);
  Vmm_NewRoot := VMM_OK;
end;

{ Entry cấp 4 mà user không được đụng: trùng entry của kernel (bảng dùng chung). }
function SharedWithKernel(rootArr: PQWord; i4: QWord): Boolean;
begin
  SharedWithKernel := ((rootArr[i4] and ENTRY_PRESENT) <> 0) and (rootArr[i4] = Vmm_Pml4[i4]);
end;

function Vmm_SetLeaf(root, va, phys, flags: QWord; var newTables: Cardinal): Integer;
var
  irq: Byte;
  r4: PQWord;
  i4, i3, i2, i1: QWord;
  e: QWord;
  t3, t2, t1: PQWord;
  nt: Pointer;
  res: Integer;
begin
  newTables := 0;
  Vmm_SetLeaf := VMM_E_RANGE;
  if (root = 0) or (root >= PhysLimit) or (root = Vmm_Pml4Phys) or ((root and $FFF) <> 0) then Exit;
  if ((va and $FFF) <> 0) or (va >= USER_VA_TOP) then Exit;       { chặn trước khi tách chỉ số: mỗi tầng chỉ lấy 9 bit }
  if ((phys and $FFF) <> 0) or ((phys and not PHYS_ADDR_MASK) <> 0) then Exit;
  if (flags and ENTRY_PRESENT) = 0 then Exit;
  r4 := PQWord(root);
  i4 := (va shr 39) and $1FF; i3 := (va shr 30) and $1FF; i2 := (va shr 21) and $1FF; i1 := (va shr 12) and $1FF;
  res := VMM_E_RANGE;
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);
  repeat
    if SharedWithKernel(r4, i4) then Break;
    if (r4[i4] and ENTRY_PRESENT) = 0 then begin
      nt := AllocateTable; if nt = nil then begin res := VMM_E_NOMEM; Break; end;
      Inc(newTables); r4[i4] := QWord(nt) or ENTRY_TABLE;
    end;
    t3 := PQWord(EntryToPtr(r4[i4])); if t3 = nil then Break;
    e := t3[i3];
    if (e and ENTRY_PRESENT) = 0 then begin
      nt := AllocateTable; if nt = nil then begin res := VMM_E_NOMEM; Break; end;
      Inc(newTables); t3[i3] := QWord(nt) or ENTRY_TABLE; e := t3[i3];
    end;
    if (e and ENTRY_HUGE) <> 0 then Break;                         { trang 1 GiB: không phải con trỏ bảng }
    t2 := PQWord(EntryToPtr(e)); if t2 = nil then Break;
    e := t2[i2];
    if (e and ENTRY_PRESENT) = 0 then begin
      nt := AllocateTable; if nt = nil then begin res := VMM_E_NOMEM; Break; end;
      Inc(newTables); t2[i2] := QWord(nt) or ENTRY_TABLE; e := t2[i2];
    end;
    if (e and ENTRY_HUGE) <> 0 then Break;                         { trang 2 MiB: ví dụ ánh xạ danh tính }
    t1 := PQWord(EntryToPtr(e)); if t1 = nil then Break;
    t1[i1] := phys or flags or ENTRY_PRESENT;
    if root = (Vmm_ReadCr3 and PHYS_ADDR_MASK) then Vmm_FlushTlb(Pointer(va));
    res := VMM_OK;
  until True;
  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
  Vmm_SetLeaf := res;
end;

function Vmm_GetLeaf(root, va: QWord; var phys, flags: QWord): Boolean;
var
  irq: Byte;
  r4, t: PQWord;
  e: QWord;
begin
  Vmm_GetLeaf := False;
  if (root = 0) or (root >= PhysLimit) or (va >= USER_VA_TOP) then Exit;
  r4 := PQWord(root);
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);
  repeat
    e := r4[(va shr 39) and $1FF];
    if ((e and ENTRY_PRESENT) = 0) or (e = Vmm_Pml4[(va shr 39) and $1FF]) then Break;
    t := PQWord(EntryToPtr(e)); if t = nil then Break;
    e := t[(va shr 30) and $1FF];
    if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Break;
    t := PQWord(EntryToPtr(e)); if t = nil then Break;
    e := t[(va shr 21) and $1FF];
    if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Break;
    t := PQWord(EntryToPtr(e)); if t = nil then Break;
    e := t[(va shr 12) and $1FF];
    if (e and ENTRY_PRESENT) = 0 then Break;
    phys := e and PHYS_ADDR_MASK; flags := e and (not PHYS_ADDR_MASK);
    Vmm_GetLeaf := True;
  until True;
  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;

procedure Vmm_FreeUserTables(root: QWord);
var
  irq: Byte;
  r4, t3, t2: PQWord;
  i4, i3, i2: Integer;
  e: QWord;
begin
  if (root = 0) or (root >= PhysLimit) or (root = Vmm_Pml4Phys) then Exit;
  r4 := PQWord(root);
  irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);
  for i4 := 0 to 255 do begin
    if ((r4[i4] and ENTRY_PRESENT) = 0) or SharedWithKernel(r4, i4) then Continue;
    t3 := PQWord(EntryToPtr(r4[i4])); if t3 = nil then Continue;
    for i3 := 0 to 511 do begin
      e := t3[i3];
      if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Continue;
      t2 := PQWord(EntryToPtr(e)); if t2 = nil then Continue;
      for i2 := 0 to 511 do begin
        e := t2[i2];
        if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Continue;
        if EntryToPtr(e) <> nil then Pmm_FreePage(EntryToPtr(e));
      end;
      Pmm_FreePage(Pointer(t2));
    end;
    Pmm_FreePage(Pointer(t3));
  end;
  Pmm_FreePage(Pointer(r4));
  Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
end;

function Vmm_CountUserLeaves(root: QWord): QWord;
var
  irq: Byte;
  r4, t3, t2, t1: PQWord;
  i4, i3, i2, i1: Integer;
  e, n: QWord;
begin
  n := 0;
  if (root <> 0) and (root < PhysLimit) and (root <> Vmm_Pml4Phys) then begin
    r4 := PQWord(root);
    irq := Spinlock_AcquireSafe_Pas(@Vmm_Lock);
    for i4 := 0 to 255 do begin
      if ((r4[i4] and ENTRY_PRESENT) = 0) or SharedWithKernel(r4, i4) then Continue;
      t3 := PQWord(EntryToPtr(r4[i4])); if t3 = nil then Continue;
      for i3 := 0 to 511 do begin
        e := t3[i3];
        if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Continue;
        t2 := PQWord(EntryToPtr(e)); if t2 = nil then Continue;
        for i2 := 0 to 511 do begin
          e := t2[i2];
          if ((e and ENTRY_PRESENT) = 0) or ((e and ENTRY_HUGE) <> 0) then Continue;
          t1 := PQWord(EntryToPtr(e)); if t1 = nil then Continue;
          for i1 := 0 to 511 do if (t1[i1] and ENTRY_PRESENT) <> 0 then Inc(n);
        end;
      end;
    end;
    Spinlock_ReleaseSafe_Pas(@Vmm_Lock, irq);
  end;
  Vmm_CountUserLeaves := n;
end;

procedure Vmm_Walk(pml4Phys, va: QWord; out e4, e3, e2, e1: QWord);
var
  t: PQWord;
begin
  e4 := 0; e3 := 0; e2 := 0; e1 := 0;
  if (pml4Phys = 0) or (pml4Phys >= PhysLimit) then Exit;
  t := PQWord(Pointer(pml4Phys));
  e4 := t[(va shr 39) and 511];
  if ((e4 and ENTRY_PRESENT) = 0) or (EntryToPtr(e4) = nil) then Exit;
  t := PQWord(EntryToPtr(e4));
  e3 := t[(va shr 30) and 511];
  if ((e3 and ENTRY_PRESENT) = 0) or ((e3 and ENTRY_HUGE) <> 0) or (EntryToPtr(e3) = nil) then Exit;
  t := PQWord(EntryToPtr(e3));
  e2 := t[(va shr 21) and 511];
  if ((e2 and ENTRY_PRESENT) = 0) or ((e2 and ENTRY_HUGE) <> 0) or (EntryToPtr(e2) = nil) then Exit;
  t := PQWord(EntryToPtr(e2));
  e1 := t[(va shr 12) and 511];
end;

procedure AuditNote(who: Cardinal; what: PWord; va, frame: QWord);
begin
  Terminal_SetColor_Pas($00FF0000);
  Terminal_Print_Pas(W('[!] AUDIT: thread '));
  Terminal_PrintDec_Pas(who);
  Terminal_Print_Pas(what);
  Terminal_PrintHex_Pas(va);
  Terminal_Print_Pas(W(' -> free frame '));
  Terminal_PrintHex_Pas(frame);
  Terminal_Print_Pas(W(#13#10));
end;

function Vmm_AuditSpace(pml4Phys: QWord; who: Cardinal): Cardinal;
var
  pml4, pdpt, pd, pt: PQWord;
  i4, i3, i2, i1: Integer;
  e4, e3, e2, e1, va, frame: QWord;
  bad: Cardinal;
begin
  bad := 0;
  Vmm_AuditSpace := 0;
  if (pml4Phys = 0) or (pml4Phys = Vmm_Pml4Phys) or (pml4Phys >= PhysLimit) then Exit;
  pml4 := PQWord(Pointer(pml4Phys));
  for i4 := 0 to 255 do
  begin
    e4 := pml4[i4];
    if e4 = Vmm_Pml4[i4] then Continue;
    if ((e4 and ENTRY_PRESENT) = 0) or ((e4 and ENTRY_USER) = 0) or (EntryToPtr(e4) = nil) then Continue;
    if Pmm_FrameIsFree(EntryToPtr(e4)) then begin AuditNote(who, W(' table L3 of '), QWord(i4) shl 39, e4 and PHYS_ADDR_MASK); Inc(bad); Continue; end;
    pdpt := PQWord(EntryToPtr(e4));
    for i3 := 0 to 511 do
    begin
      e3 := pdpt[i3];
      if ((e3 and ENTRY_PRESENT) = 0) or ((e3 and ENTRY_USER) = 0) or (EntryToPtr(e3) = nil) then Continue;
      if Pmm_FrameIsFree(EntryToPtr(e3)) then begin AuditNote(who, W(' table L2 of '), (QWord(i4) shl 39) or (QWord(i3) shl 30), e3 and PHYS_ADDR_MASK); Inc(bad); Continue; end;
      pd := PQWord(EntryToPtr(e3));
      for i2 := 0 to 511 do
      begin
        e2 := pd[i2];
        if ((e2 and ENTRY_PRESENT) = 0) or ((e2 and ENTRY_USER) = 0) or
           ((e2 and ENTRY_HUGE) <> 0) or (EntryToPtr(e2) = nil) then Continue;
        va := (QWord(i4) shl 39) or (QWord(i3) shl 30) or (QWord(i2) shl 21);
        if Pmm_FrameIsFree(EntryToPtr(e2)) then begin AuditNote(who, W(' table L1 of '), va, e2 and PHYS_ADDR_MASK); Inc(bad); Continue; end;
        pt := PQWord(EntryToPtr(e2));
        for i1 := 0 to 511 do
        begin
          e1 := pt[i1];
          if ((e1 and ENTRY_PRESENT) = 0) or ((e1 and ENTRY_USER) = 0) then Continue;
          frame := e1 and PHYS_ADDR_MASK;
          if (frame = 0) or (frame >= PhysLimit) then Continue;
          if Pmm_FrameIsFree(Pointer(frame)) then
          begin
            AuditNote(who, W(' maps '), va or (QWord(i1) shl 12), frame);
            Inc(bad);
          end;
        end;
      end;
    end;
  end;
  Vmm_AuditSpace := bad;
end;

{ ── cdecl exports for VMM.cs ── }
procedure Vmm_Init_Pas; cdecl; public name 'Vmm_Init_Pas';
begin
  Vmm_Init;
end;

procedure Vmm_MapPage_Pas(physAddr, virtAddr, flags: QWord); cdecl; public name 'Vmm_MapPage_Pas';
begin
  Vmm_MapPage(physAddr, virtAddr, flags);
end;

procedure Vmm_MapPageIn_Pas(physAddr, virtAddr, flags: QWord; pml4Dir: Pointer); cdecl; public name 'Vmm_MapPageIn_Pas';
begin
  Vmm_MapPageIn(physAddr, virtAddr, flags, pml4Dir);
end;

procedure Vmm_MapHugePage_Pas(physAddr, virtAddr: QWord); cdecl; public name 'Vmm_MapHugePage_Pas';
begin
  Vmm_MapHugePage(physAddr, virtAddr);
end;

procedure Vmm_DestroyUserSpace_Pas(pml4Phys: QWord); cdecl; public name 'Vmm_DestroyUserSpace_Pas';
begin
  Vmm_DestroyUserSpace(pml4Phys);
end;

function Vmm_GetPml4_Pas: Pointer; cdecl; public name 'Vmm_GetPml4_Pas';
begin
  Vmm_GetPml4_Pas := Vmm_GetPml4;
end;

end.
