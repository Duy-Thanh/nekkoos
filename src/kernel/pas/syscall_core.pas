{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: syscall_core - architecture-independent syscall bodies.

  Everything here is policy over generic kernel services (scheduler, pmm,
  console, ata lock). Address spaces are reached only through arch_hal, so
  this unit does not change when another architecture is added. The parts
  that touch hardware directly stay in the architecture's syscall_impl.
  The Disp_* functions return a status code, NOT an RSP (AGENTS.md 2.3).
  =========================================================================
}
unit syscall_core;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ Syscall 12: map `numPages` (arg 2) of physical memory starting at arg 1 into
  the caller, for driver daemons (MMIO, firmware tables). Root only; anyone
  else is marked phantom-dead. Returns via ctx the user address of arg 1, or 0.
  Status code, NOT an RSP (AGENTS.md 2.3). }
function Disp_MapPhysicalMemory(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
{ Syscall 102: allocate `numPages` (arg 1, 1..16) of physically contiguous,
  zeroed memory for a driver daemon to hand to a DMA-capable device. Root only;
  anyone else is marked phantom-dead. Returns the user address in the primary
  result and the physical address in the secondary one (Ctx_SetRet2).
  Status code, NOT an RSP. }
function Disp_AllocDma(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
{ Syscall 103: give back `pages` (arg 2, 1..256) of the caller's own memory
  starting at the page-aligned user address in arg 1, e.g. blocks from AllocMem
  or AllocDma. Returns (primary result) how many pages were actually mapped and
  are now released; pages that were not mapped are skipped. The virtual
  addresses are not reused (allocation is a bump pointer); the frames are.
  Status code, NOT an RSP. }
function Disp_FreeMem(threadId: Integer; ctx: PQWord): QWord;
function Disp_Print(threadId: Integer; str: PWord): QWord;
function Disp_DrawPixel(threadId: Integer; x, y, color: QWord): QWord;
function Disp_ClearScreen(threadId: Integer; color: QWord): QWord;
function Disp_SetUID(threadId: Integer; targetUID: Cardinal): QWord;
function Disp_SetGID(threadId: Integer; targetGID: Cardinal): QWord;
function Disp_GlobalSharedMemory(threadId: Integer): QWord;
function Disp_AllocateHeap(threadId: Integer; numPages: QWord; isKing: Boolean): QWord;
function Disp_SharedMemoryPipeline(callerId, targetPid: Integer; numPages: QWord;
  outTargetVAddr: PQWord): QWord;
procedure Disp_ResetCursor;
{ Syscall 117: the console server takes over the text screen. Maps the output
  ring into the caller and returns its address; the second result is the text
  cursor at that moment (x in the low half, y in the high half). 0 = refused. }
procedure Disp_ConsoleAttach(callerId: Integer; ctx: PQWord);

implementation

uses console, kstring, libc, pmm, scheduler, kstate, syscall_security, terminal, arch_hal, uvm;

const
  PAGE = HAL_PAGE_SIZE;

function PhysLimit: QWord; inline;
begin
  PhysLimit := Pmm_GetTotalPages * PAGE;
end;

function MayUseScreen(threadId: Integer): Boolean;
var
  fg: Integer;
begin
  fg := Sched_GetForegroundTask;
  MayUseScreen := not ((fg >= 0) and (fg < Sched_GetThreadCount) and
    (Sched_GetThreadActive(fg) <> 0) and (fg <> threadId));
end;

{ ── Syscall 12: map physical memory ───────────────────────────────────────── }

function Disp_MapPhysicalMemory(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
var
  physAddr, numPages, alignedPhys, offset, virtAddr, space, p: QWord;
  irq: Boolean;
begin
  Disp_MapPhysicalMemory := 0;
  if not isKing then
  begin
    Sched_SetThreadPhantomDead(threadId, 1);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  physAddr := Ctx_GetArg(ctx, 1);
  numPages := Ctx_GetArg(ctx, 2);
  if (numPages = 0) or (numPages > 256) then begin Ctx_SetRet(ctx, 0); Exit; end;

  irq := Sched_AcquireSchedLockSafe;

  alignedPhys := physAddr and (not QWord(PAGE - 1));
  offset := physAddr and (PAGE - 1);
  virtAddr := Sched_GetThreadHeapBase(threadId);

  space := Sched_GetThreadAddrSpaceRaw(threadId);
  if (not Hal_AddressSpaceValid(space)) or (space <> Hal_CurrentAddressSpace) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  { The page after the window stays unmapped: that is the guard. }
  if not Uvm_MapDevice(space, virtAddr, alignedPhys, numPages) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  Sched_SetThreadHeapBase(threadId, Sched_GetThreadHeapBase(threadId) + numPages * PAGE + PAGE);
  Sched_ReleaseSchedLockSafe(irq);

  Ctx_SetRet(ctx, virtAddr + offset);
  Disp_MapPhysicalMemory := 1;
end;

{ ── Syscall 102: DMA buffers ─────────────────────────────────────────────── }

function Disp_AllocDma(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
const
  MAX_DMA_PAGES = 16;
var
  numPages, phys, virtAddr, space, p: QWord;
  irq: Boolean;
begin
  Disp_AllocDma := 0;
  { Read the argument before writing any result: on ARM64 the second result
    register (x1) is also argument 1. }
  numPages := Ctx_GetArg(ctx, 1);
  Ctx_SetRet(ctx, 0);
  Ctx_SetRet2(ctx, 0);
  if not isKing then
  begin
    Sched_SetThreadPhantomDead(threadId, 1);
    Exit;
  end;
  if (numPages = 0) or (numPages > MAX_DMA_PAGES) then Exit;

  phys := QWord(Pmm_AllocateContiguousPages(numPages));
  if phys = 0 then Exit;

  irq := Sched_AcquireSchedLockSafe;
  space := Sched_GetThreadAddrSpaceRaw(threadId);
  if (not Hal_AddressSpaceValid(space)) or (space <> Hal_CurrentAddressSpace) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    for p := 0 to numPages - 1 do Pmm_FreePage(Pointer(phys + p * PAGE));
    Exit;
  end;
  virtAddr := Sched_GetThreadHeapBase(threadId);
  if not Uvm_MapDma(space, virtAddr, phys, numPages) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    for p := 0 to numPages - 1 do Pmm_FreePage(Pointer(phys + p * PAGE));
    Exit;
  end;
  Sched_SetThreadHeapBase(threadId, virtAddr + numPages * PAGE + PAGE);
  Sched_SetThreadPhysPages(threadId, Sched_GetThreadPhysPages(threadId) + Cardinal(numPages));
  Sched_SetThreadVirtPages(threadId, Sched_GetThreadVirtPages(threadId) + Cardinal(numPages) + 1);
  Sched_ReleaseSchedLockSafe(irq);

  Ctx_SetRet(ctx, virtAddr);
  Ctx_SetRet2(ctx, phys);
  Disp_AllocDma := 1;
end;

{ ── Syscall 103: free memory ──────────────────────────────────────────────── }

function Disp_FreeMem(threadId: Integer; ctx: PQWord): QWord;
var
  va, pages, i, phys, space, freed: QWord;
  irq: Boolean;
begin
  Disp_FreeMem := 0;
  va := Ctx_GetArg(ctx, 1);
  pages := Ctx_GetArg(ctx, 2);
  Ctx_SetRet(ctx, 0);
  if (pages = 0) or (pages > 256) or ((va and (PAGE - 1)) <> 0) or (va < PAGE) then Exit;
  if va + pages * PAGE < va then Exit;                     { wrap }

  irq := Sched_AcquireSchedLockSafe;
  space := Sched_GetThreadAddrSpaceRaw(threadId);
  { Only what AllocMem and friends handed out: never the program image, its
    stack or anything else below the heap. }
  if (not Hal_AddressSpaceValid(space)) or (space <> Hal_CurrentAddressSpace) or
     (va < Sched_GetThreadHeapStart(threadId)) or
     (va + pages * PAGE > Sched_GetThreadHeapBase(threadId)) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;
  freed := Uvm_Free(space, va, pages);
  if freed > 0 then
  begin
    if Sched_GetThreadPhysPages(threadId) >= freed then
      Sched_SetThreadPhysPages(threadId, Sched_GetThreadPhysPages(threadId) - Cardinal(freed))
    else
      Sched_SetThreadPhysPages(threadId, 0);
  end;
  Sched_ReleaseSchedLockSafe(irq);
  Ctx_SetRet(ctx, freed);
  Disp_FreeMem := 1;
end;

{ ── Console I/O ──────────────────────────────────────────────────────────── }

function Disp_Print(threadId: Integer; str: PWord): QWord;
const
  MAX_PRINT = 8192;
  CHUNK = 128;
var
  irq: Boolean;
  buf: array[0..CHUNK - 1] of Word;
  at, space, got: QWord;
  left, i, want: Integer;
  nul: Boolean;
begin
  { The string is copied out of user memory a piece at a time (never past a page
    boundary), so no user pointer is dereferenced and an unmapping mid-print
    just ends the print (CVE-2026-003). }
  space := Sched_GetThreadAddrSpaceRaw(threadId);
  at := QWord(str);
  irq := Con_ScreenLockAcquire;
  left := MAX_PRINT;
  while left > 0 do
  begin
    want := left; if want > CHUNK then want := CHUNK;
    if not Uvm_CopyWChunk(space, @buf[0], at, want, got, nul) then Break;
    for i := 0 to Integer(got) - 1 do Terminal_DrawChar_Pas(buf[i]);
    at := at + got * 2;
    left := left - Integer(got);
    if nul then Break;
  end;
  Con_ScreenLockRelease(irq);
  Disp_Print := 1;
end;

function Disp_DrawPixel(threadId: Integer; x, y, color: QWord): QWord;
var
  ux, uy: Cardinal;
  fb: PCardinal;
begin
  Disp_DrawPixel := 0;
  if not MayUseScreen(threadId) then Exit;

  ux := Cardinal(x);
  uy := Cardinal(y);
  if (ux >= Con_GetWidth) or (uy >= Con_GetHeight) then Exit;

  fb := Con_GetFb;
  fb[uy * Con_GetScanLine + ux] := Cardinal(color);
  Disp_DrawPixel := 1;
end;

function Disp_ClearScreen(threadId: Integer; color: QWord): QWord;
begin
  Disp_ClearScreen := 0;
  if not MayUseScreen(threadId) then Exit;
  Con_Clear(Cardinal(color));
  Disp_ClearScreen := 1;
end;

procedure Disp_ResetCursor;
var
  irq: Boolean;
begin
  irq := Con_ScreenLockAcquire;
  Terminal_SetCursor_Pas(0, 0);
  Con_ScreenLockRelease(irq);
end;

{ Make sure the MPU trap page exists and is mapped over the thread's shared
  window, so the next access from a now-untrusted thread faults. }
procedure ArmTrapPage(threadId: Integer);
var
  pml4, trapFrame: QWord;
begin
  if kstate_MpuTrapPage_Phys = 0 then kstate_MpuTrapPage_Phys := QWord(Pmm_AllocatePage);
  if Sched_GetThreadSharedMemVirt(threadId) <> 0 then
  begin
    pml4 := Sched_GetThreadAddrSpaceRaw(threadId);
    if Hal_AddressSpaceValid(pml4) and Pmm_RefPage(Pointer(kstate_MpuTrapPage_Phys)) then
    begin
      { The trap page replaces the thread's private shared-memory page; hand
        the old frame back instead of leaking it (and forget it: the thread
        record must not name a frame that is no longer the thread's). }
      Uvm_Free(pml4, Sched_GetThreadSharedMemVirt(threadId), 1);
      Sched_SetThreadSharedMemPhys(threadId, 0);
      trapFrame := kstate_MpuTrapPage_Phys;
      if not Uvm_MapFrames(pml4, Sched_GetThreadSharedMemVirt(threadId), @trapFrame, 1, False) then
        Pmm_FreePage(Pointer(kstate_MpuTrapPage_Phys));      { the reference taken above }
    end;
  end;
end;

function Disp_SetUID(threadId: Integer; targetUID: Cardinal): QWord;
var
  cur: Cardinal;
begin
  cur := Sched_GetThreadUID(threadId);
  if (cur = 0) or (targetUID = cur) then
  begin
    Sched_SetThreadUID(threadId, targetUID);
    { Becoming an ordinary user gives up every right. }
    if targetUID <> 0 then Sched_SetThreadCaps(threadId, 0);
    Disp_SetUID := 1;
    Exit;
  end;
  ArmTrapPage(threadId);
  Disp_SetUID := 0;
end;

function Disp_SetGID(threadId: Integer; targetGID: Cardinal): QWord;
var
  cur: Cardinal;
begin
  cur := Sched_GetThreadGID(threadId);
  if (cur = 0) or (Sched_GetThreadUID(threadId) = 0) or (targetGID = cur) then
  begin
    Sched_SetThreadGID(threadId, targetGID);
    Disp_SetGID := 1;
    Exit;
  end;
  ArmTrapPage(threadId);
  Disp_SetGID := 0;
end;

function Disp_GlobalSharedMemory(threadId: Integer): QWord;
var
  irq: Boolean;
  globalPhys, allocPhys, allocPage, threadPml4, currentPml4, cand, p, virt: QWord;
  frames: array[0..4] of QWord;
  nf: QWord;
begin
  Disp_GlobalSharedMemory := 0;
  irq := Sched_AcquireSchedLockSafe;
  globalPhys := kstate_SharedRAM_Phys;

  if globalPhys = 0 then
  begin
    allocPhys := QWord(Pmm_AllocateContiguousPages(5));
    if allocPhys = 0 then begin Sched_ReleaseSchedLockSafe(irq); Exit; end;
    globalPhys := allocPhys;
    kstate_SharedRAM_Phys := allocPhys;
  end;

  if Sched_GetThreadSharedMemPhys(threadId) = 0 then
  begin
    allocPage := QWord(Pmm_AllocatePage);
    if allocPage = 0 then begin Sched_ReleaseSchedLockSafe(irq); Exit; end;

    Sched_SetThreadSharedMemPhys(threadId, allocPage);
    Sched_SetThreadPhysPages(threadId, Sched_GetThreadPhysPages(threadId) + 1);
    Sched_SetThreadVirtPages(threadId, Sched_GetThreadVirtPages(threadId) + 5);
    virt := Sched_GetThreadHeapBase(threadId);
    Sched_SetThreadSharedMemVirt(threadId, virt);

    threadPml4 := Sched_GetThreadAddrSpaceRaw(threadId);
    if not Hal_AddressSpaceValid(threadPml4) then begin Sched_ReleaseSchedLockSafe(irq); Exit; end;
    if (globalPhys = 0) or (globalPhys >= PhysLimit) then
    begin
      Sched_ReleaseSchedLockSafe(irq);
      Exit;
    end;
    currentPml4 := Hal_CurrentAddressSpace;
    if threadPml4 <> currentPml4 then begin Sched_ReleaseSchedLockSafe(irq); Exit; end;

    { Page 0 is private to the thread; pages 1-4 are the shared window. }
    frames[0] := allocPage;
    nf := 1;
    for p := 1 to 4 do
    begin
      cand := globalPhys + p * PAGE;
      if cand >= PhysLimit then Break;
      { The kernel keeps the allocation's own reference, so these pages
        outlive every process that maps them. }
      if not Pmm_RefPage(Pointer(cand)) then Break;
      frames[nf] := cand; Inc(nf);
    end;
    if not Uvm_MapFrames(currentPml4, virt, @frames, nf, True) then
    begin
      for p := 1 to nf - 1 do Pmm_FreePage(Pointer(frames[p]));
      Pmm_FreePage(Pointer(allocPage));
      Sched_SetThreadSharedMemPhys(threadId, 0);
      Sched_SetThreadSharedMemVirt(threadId, 0);
      Sched_ReleaseSchedLockSafe(irq);
      Exit;
    end;

    Sched_SetThreadHeapBase(threadId, Sched_GetThreadHeapBase(threadId) + PAGE * 5);
  end;

  Disp_GlobalSharedMemory := Sched_GetThreadSharedMemVirt(threadId);
  Sched_ReleaseSchedLockSafe(irq);
end;

function Disp_AllocateHeap(threadId: Integer; numPages: QWord; isKing: Boolean): QWord;
var
  irq: Boolean;
  virtAddr, threadPml4, currentPml4: QWord;
begin
  Disp_AllocateHeap := 0;
  if numPages = 0 then
  begin
    Disp_AllocateHeap := Sched_GetThreadHeapBase(threadId);
    Exit;
  end;
  if (not isKing) and (numPages > 256) then
  begin
    Sched_SetThreadPhantomDead(threadId, 1);
    Exit;
  end;
  if numPages > 1024 then Exit;

  irq := Sched_AcquireSchedLockSafe;

  virtAddr := Sched_GetThreadHeapBase(threadId);

  threadPml4 := Sched_GetThreadAddrSpaceRaw(threadId);
  currentPml4 := Hal_CurrentAddressSpace;
  if (not Hal_AddressSpaceValid(threadPml4)) or (threadPml4 <> currentPml4) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  { The page after the block stays unmapped: that is the guard. }
  if not Uvm_AllocAnon(currentPml4, virtAddr, numPages) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  Sched_SetThreadPhysPages(threadId, Sched_GetThreadPhysPages(threadId) + Cardinal(numPages));
  Sched_SetThreadVirtPages(threadId, Sched_GetThreadVirtPages(threadId) + Cardinal(numPages) + 1);
  Sched_SetThreadHeapBase(threadId, Sched_GetThreadHeapBase(threadId) + numPages * PAGE + PAGE);

  Sched_ReleaseSchedLockSafe(irq);
  Disp_AllocateHeap := virtAddr;
end;

function Disp_SharedMemoryPipeline(callerId, targetPid: Integer; numPages: QWord;
  outTargetVAddr: PQWord): QWord;
var
  irq: Boolean;
  myVAddr, targetVAddr, targetPml4, myPml4, currentPml4: QWord;
begin
  Disp_SharedMemoryPipeline := 0;
  if (targetPid < 0) or (targetPid >= Sched_GetThreadCount) then Exit;
  if (numPages = 0) or (numPages > 4096) then Exit;

  irq := Sched_AcquireSchedLockSafe;

  { Look at the target only under the lock: a thread that ends takes its
    address space down right after it stops being active, and mapping into a
    space that is being freed writes into frames that may belong to others. }
  if (Sched_GetThreadActive(targetPid) = 0) or (Sched_GetThreadActive(targetPid) = 4) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  myVAddr := Sched_GetThreadHeapBase(callerId);
  targetVAddr := Sched_GetThreadHeapBase(targetPid);
  targetPml4 := Sched_GetThreadAddrSpaceRaw(targetPid);
  myPml4 := Sched_GetThreadAddrSpaceRaw(callerId);

  if (not Hal_AddressSpaceValid(myPml4)) or (not Hal_AddressSpaceValid(targetPml4)) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  currentPml4 := Hal_CurrentAddressSpace;
  if myPml4 <> currentPml4 then begin Sched_ReleaseSchedLockSafe(irq); Exit; end;

  { Fresh frames mapped into both spaces, each mapping holding its own reference:
    whoever dies first drops only its share, the other keeps a valid mapping.
    Mapping into a space that is not the loaded one is fine; it had no mapping
    here before, so there is no stale translation to flush. }
  if not Uvm_AllocShared(myPml4, myVAddr, numPages, targetPml4, targetVAddr) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;
  Sched_SetThreadPhysPages(callerId, Sched_GetThreadPhysPages(callerId) + Cardinal(numPages));
  Sched_SetThreadVirtPages(callerId, Sched_GetThreadVirtPages(callerId) + Cardinal(numPages));
  Sched_SetThreadHeapBase(callerId, Sched_GetThreadHeapBase(callerId) + numPages * PAGE);

  Sched_SetThreadVirtPages(targetPid, Sched_GetThreadVirtPages(targetPid) + Cardinal(numPages));
  Sched_SetThreadHeapBase(targetPid, Sched_GetThreadHeapBase(targetPid) + numPages * PAGE);

  Sched_ReleaseSchedLockSafe(irq);

  { If the loaded space changed under us, the mappings went to the wrong one. }
  if myPml4 = Hal_CurrentAddressSpace then
    Hal_ActivateAddressSpace(myPml4)
  else
    Exit;

  outTargetVAddr^ := targetVAddr;
  Disp_SharedMemoryPipeline := myVAddr;
end;

{ ── Syscall 117: console ring ────────────────────────────────────────────── }

const
  CON_RING_PAGES = 65;   { one header page + 64 pages of 512 entries }

var
  gConRing: QWord = 0;

procedure Disp_ConsoleAttach(callerId: Integer; ctx: PQWord);
var
  irq: Boolean;
  va, space, p, q, cx, cy: QWord;
  ringFrames: array[0..CON_RING_PAGES - 1] of QWord;
  cxc, cyc: Cardinal;
begin
  Ctx_SetRet(ctx, 0);
  Ctx_SetRet2(ctx, 0);

  { One server at a time. A dead holder clears this in the scheduler. }
  if (kstate_ConsoleDaemonId <> 0) and (Cardinal(callerId) <> kstate_ConsoleDaemonId) then Exit;

  if gConRing = 0 then
  begin
    gConRing := QWord(Pmm_AllocateContiguousPages(CON_RING_PAGES));
    if gConRing = 0 then Exit;
    MemSet(Pointer(gConRing), 0, CON_RING_PAGES * PAGE);
  end;

  irq := Sched_AcquireSchedLockSafe;
  space := Sched_GetThreadAddrSpaceRaw(callerId);
  if (not Hal_AddressSpaceValid(space)) or (space <> Hal_CurrentAddressSpace) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;
  va := Sched_GetThreadHeapBase(callerId);
  { The kernel keeps its own reference; the server's mapping adds one per page,
    so the ring outlives a server that dies. }
  for p := 0 to CON_RING_PAGES - 1 do
  begin
    ringFrames[p] := gConRing + p * PAGE;
    if not Pmm_RefPage(Pointer(ringFrames[p])) then
    begin
      q := p;
      while q > 0 do begin Dec(q); Pmm_FreePage(Pointer(ringFrames[q])); end;
      Sched_ReleaseSchedLockSafe(irq);
      Exit;
    end;
  end;
  if not Uvm_MapFrames(space, va, @ringFrames, CON_RING_PAGES, True) then
  begin
    for p := 0 to CON_RING_PAGES - 1 do Pmm_FreePage(Pointer(ringFrames[p]));
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;
  Sched_SetThreadVirtPages(callerId, Sched_GetThreadVirtPages(callerId) + CON_RING_PAGES);
  Sched_SetThreadHeapBase(callerId, va + CON_RING_PAGES * PAGE + PAGE);
  Sched_ReleaseSchedLockSafe(irq);

  irq := Con_ScreenLockAcquire;
  Terminal_GetCursor_Pas(cxc, cyc);
  cx := cxc; cy := cyc;
  Terminal_SetColor_Pas($0000FF00);
  Terminal_Print_Pas(W('[+] Console server took over the screen.'#13#10));
  kstate_ConsoleDaemonId := Cardinal(callerId);
  Terminal_SetSink_Pas(Pointer(gConRing), (CON_RING_PAGES - 1) * 512);
  Con_ReleaseShadowBuffer;
  Con_ScreenLockRelease(irq);

  Ctx_SetRet(ctx, va);
  Ctx_SetRet2(ctx, cx or (cy shl 32));
end;

end.
