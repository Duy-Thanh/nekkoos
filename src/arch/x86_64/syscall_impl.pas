{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: syscall_impl - the x86_64 specific syscall bodies.
  PORTED FROM: src/arch/x86_64/SyscallImpl.cs and ContextLayout.cs.

  Syscalls that touch paging, the framebuffer, I/O ports or the keyboard
  mailbox live here so the generic dispatcher stays architecture-neutral.

  CONTRACT THAT HAS ALREADY CAUSED A TRIPLE FAULT (AGENTS.md section 2.3):
  IsrSyscall does `mov rsp, rax; iretq` with whatever the dispatcher returns.
  No Disp_* returns an RSP. Every Disp_* returns a
  success/failure code and the dispatcher must discard it and fall through to
  `return currentRsp`; returning it instead sets RSP to 0 or 1.
  =========================================================================
}
unit syscall_impl;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ The functions below return a status code, NOT an RSP. }
function Disp_HardwareReport(hwType: Cardinal; payload: QWord; isKing: Boolean): QWord;
function Disp_MapFramebuffer(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
function Disp_FramebufferDims(ptrWidth, ptrHeight, ptrScanLine: PQWord): QWord;
function Disp_RedirectFramebuffer(newFb: QWord; w, h, sl: Cardinal; isKing: Boolean): QWord;
procedure Disp_GrantPortAccess(port: Word; threadId: Integer; isKing: Boolean);

implementation

uses syscall_core, arch_interface, console, gdt, ipc_kernel, kstate,
  pmm, scheduler, syscall_security, terminal, vmm, apic, arch_hal;

const
  PHYS_MASK = QWord($000FFFFFFFFFF000);
  PAGE      = 4096;

  { IPC mailbox record, see ipc_kernel.pas. }
  MSG_SIZE        = 24;
  MSG_OFF_TYPE    = 0;
  MSG_OFF_SENDER  = 4;
  MSG_OFF_LOCKED  = 12;
  MSG_OFF_PAYLOAD = 16;

{ ── Shared helpers ───────────────────────────────────────────────────────── }

function PhysLimit: QWord; inline;
begin
  PhysLimit := Pmm_GetTotalPages * PAGE;
end;

{ A page-table root that is plausible: non-zero, canonical, inside RAM. }
function RootOk(pml4: QWord): Boolean; inline;
begin
  RootOk := (pml4 <> 0) and (pml4 < PhysLimit) and Vmm_IsCanonical(pml4);
end;

function CurrentRoot: QWord; inline;
begin
  CurrentRoot := Vmm_ReadCr3 and PHYS_MASK;
end;

{ ── Syscall 12: map physical memory ──────────────────────────────────────── }

{ ── Syscall 13: hardware report ──────────────────────────────────────────── }

function Disp_HardwareReport(hwType: Cardinal; payload: QWord; isKing: Boolean): QWord;
begin
  Disp_HardwareReport := 0;
  if not isKing then Exit;
  case hwType of
    1: begin Apic_Init(payload); Disp_HardwareReport := 1; end;
    2: begin Apic_SetCoreCount(Cardinal(payload)); Disp_HardwareReport := 1; end;
    3: begin Apic_SetIoApicBase(payload); Disp_HardwareReport := 1; end;
  end;
end;

{ ── Syscalls 50-52: framebuffer ──────────────────────────────────────────── }

function Disp_MapFramebuffer(threadId: Integer; isKing: Boolean; ctx: PQWord): QWord;
var
  fbPhys, fbSize, vAddr, numPages, pml4, currentPml4, p: QWord;
  irq: Boolean;
begin
  Disp_MapFramebuffer := 0;
  if not isKing then
  begin
    Sched_SetThreadPhantomDead(threadId, 1);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  fbPhys := Con_GetBootFbBase;
  fbSize := QWord(Con_GetScanLine) * Con_GetHeight * 4;

  vAddr := Sched_GetThreadHeapBase(threadId);
  numPages := (fbSize + 4095) div 4096;
  pml4 := Sched_GetThreadAddrSpaceRaw(threadId);

  if not RootOk(pml4) then begin Ctx_SetRet(ctx, 0); Exit; end;

  irq := Sched_AcquireSchedLockSafe;
  currentPml4 := CurrentRoot;
  if pml4 <> currentPml4 then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  for p := 0 to numPages - 1 do
    Vmm_MapPageIn(fbPhys + p * PAGE, vAddr + p * PAGE, HAL_MAP_USER_RW, Pointer(currentPml4));

  Sched_SetThreadHeapBase(threadId, Sched_GetThreadHeapBase(threadId) + numPages * PAGE + PAGE);
  Sched_SetThreadVirtPages(threadId, Sched_GetThreadVirtPages(threadId) + Cardinal(numPages));
  Sched_ReleaseSchedLockSafe(irq);

  Ctx_SetRet(ctx, vAddr);
  Disp_MapFramebuffer := 1;
end;

function Disp_FramebufferDims(ptrWidth, ptrHeight, ptrScanLine: PQWord): QWord;
begin
  if (ptrWidth <> nil) and IsUserRange(QWord(ptrWidth), 8, True) then ptrWidth^ := Con_GetWidth;
  if (ptrHeight <> nil) and IsUserRange(QWord(ptrHeight), 8, True) then ptrHeight^ := Con_GetHeight;
  if (ptrScanLine <> nil) and IsUserRange(QWord(ptrScanLine), 8, True) then ptrScanLine^ := Con_GetScanLine;
  Disp_FramebufferDims := 1;
end;

function Disp_RedirectFramebuffer(newFb: QWord; w, h, sl: Cardinal; isKing: Boolean): QWord;
begin
  Disp_RedirectFramebuffer := 0;
  if not isKing then Exit;
  if IsUserRange(newFb, QWord(sl) * h * 4, False) then
  begin
    Con_RedirectOutput(PCardinal(Pointer(newFb)), w, h, sl);
    Disp_RedirectFramebuffer := 1;
  end;
end;

{ ── I/O ports, IDs, memory ───────────────────────────────────────────────── }

procedure Disp_GrantPortAccess(port: Word; threadId: Integer; isKing: Boolean);
begin
  if not isKing then
  begin
    Sched_SetThreadPhantomDead(threadId, 1);
    Exit;
  end;
  Hal_GrantIoPort(threadId, port);
end;

end.
