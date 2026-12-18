{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: syscall_dispatch - the syscall switch.
  PORTED FROM: src/kernel/Syscall.cs.

  Entered from IsrSyscall (Hardware.asm) with the saved RSP; whatever this
  returns becomes the new RSP (`mov rsp, rax; iretq`).

  >>> THE RULE (AGENTS.md section 2.3, cost a triple fault twice) <<<
  A handler may return a *different* RSP only when it really switched
  threads, i.e. the value came from Sched_SwitchTask.
  Every other case must leave the function through the final
  `SyscallHandler := currentRsp`. The Disp_* helpers return success codes
  (0 or 1); using one as a return value reboots the machine.

  To make that hard to get wrong here, the case bodies never assign to the
  function result. `switched` is the only way out early, and it is set
  from Sched_SwitchTask alone.
  =========================================================================
}
unit syscall_dispatch;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

implementation

uses arch_interface, console, kstring, libc, pmm, scheduler, ipc, ipc_kernel,
  kstate, syscall_security, syscall_impl, syscall_core, arch_hal,
  proc_syscalls, caps;

const
  PRIVILEGED_DEAD = QWord($DEAD);

var
  SyscallRet: QWord;

{ A pointer a ring-3 caller handed us must lie in user space and be mapped
  present+user in its own address space. }
function UserPtrOk(ptr: QWord): Boolean;
var
  tid: Integer;
begin
  UserPtrOk := False;
  if ptr < $1000 then Exit;
  tid := Sched_GetCurrentThreadId;
  if (tid < 0) or (tid >= Sched_GetThreadCount) then Exit;
  UserPtrOk := Hal_IsUserPageMapped(Sched_GetThreadAddrSpaceRaw(tid), ptr);
end;

{ Bytes of ProcessInfo as the user-space struct lays it out (packed, 55 bytes):
    0 ID u32 | 4 UID u32 | 8 GID u32 | 12 Active | 13 IsJailed | 14 IsPhantomDead
    15 HeapMemory u64 | 23 Name[16] | 39 CpuTicks u64 | 47 PhysPages u32 | 51 VirtPages u32 }
procedure FillProcessInfo(info: PByte; targetId: Cardinal; reveal: Boolean);
var
  t: Integer;
  name: PByte;
begin
  t := Integer(targetId);
  PCardinal(info + 0)^ := targetId;
  PCardinal(info + 4)^ := Sched_GetThreadUID(t);
  PCardinal(info + 8)^ := Sched_GetThreadGID(t);
  info[12] := Sched_GetThreadActive(t);
  info[13] := Sched_GetThreadJailed(t);
  info[14] := Sched_GetThreadPhantomDead(t);
  { The real heap base is only for root or the process itself: handing it to
    anyone helps locating the daemons running as root. }
  if reveal then PQWord(info + 15)^ := Sched_GetThreadHeapBase(t)
  else PQWord(info + 15)^ := 0;
  name := Sched_GetThreadName(t);
  if name <> nil then MemCopy(info + 23, name, 16);
  PQWord(info + 39)^ := Sched_GetThreadCpuTicks(t);
  PCardinal(info + 47)^ := Sched_GetThreadPhysPages(t);
  PCardinal(info + 51)^ := Sched_GetThreadVirtPages(t);
end;

{ How long IpcCall waits for an answer before giving up. }
const
  CALL_TIMEOUT_MS = 5000;

{ The checks every message goes through, shared by Send (5) and Call (105).
  Returns 0 when refused (or the queue is full), 1 when queued, 2 when a jailed
  sender was caught talking to the kernel (the message is dropped and the
  sender is marked for death). waitUntil <> 0 makes the sender block in a
  call until that tick: the wait is recorded BEFORE the message goes out, so
  an answer can never beat it. }
function SendChecked(id: Integer; callerCaps: QWord; receiverId, msgType: Cardinal;
  payload, waitUntil: QWord): Integer;
var
  irq: Boolean;
begin
  SendChecked := 0;
  if (receiverId >= Cardinal(Sched_GetThreadCount)) or
     (Sched_GetThreadActive(Integer(receiverId)) = 0) then Exit;
  if (waitUntil <> 0) and (receiverId = Cardinal(id)) then Exit;
  if (Sched_GetThreadJailed(id) = 1) and ((receiverId = 0) or (receiverId = 1)) then
  begin
    Sched_SetThreadPhantomDead(id, 1);
    if waitUntil = 0 then SendChecked := 2;
    Exit;
  end;
  { Kill / shutdown / reboot messages need the right to send them; otherwise
    any user could tell the ACPI daemon to power the machine off. }
  if (IsPrivilegedIpcType(msgType) <> 0) and ((callerCaps and CAP_IPC_PRIV) = 0) then Exit;
  { Raw sector access to the ATA daemon needs CAP_ATA_RAW, a right the kernel
    gave to the FAT16 daemon when it spawned it. }
  if (kstate_AtaDaemonId <> 0) and (receiverId = kstate_AtaDaemonId) and
     ((callerCaps and CAP_ATA_RAW) = 0) then Exit;

  if waitUntil <> 0 then
  begin
    irq := Sched_AcquireSchedLockSafe;
    Sched_SetThreadWaitingOn(id, receiverId + 1);
    Sched_SetThreadWakeUpTick(id, waitUntil);
    Sched_SetThreadActive(id, 2);
    Sched_ReleaseSchedLockSafe(irq);
  end;

  if IpcK_Send(msgType, Cardinal(id), receiverId, payload) then
  begin
    irq := Sched_AcquireSchedLockSafe;
    { A thread blocked in a call is not woken by unrelated messages; only
      its answer (or the timeout) releases it. }
    if (Sched_GetThreadActive(Integer(receiverId)) = 2) and
       (Sched_GetThreadWaitingOn(Integer(receiverId)) = 0) then
      Sched_SetThreadActive(Integer(receiverId), 1);
    Sched_SetThreadVRuntime(Integer(receiverId), Sched_GetThreadVRuntime(id));
    Sched_ReleaseSchedLockSafe(irq);
    SendChecked := 1;
  end
  else if waitUntil <> 0 then
  begin
    irq := Sched_AcquireSchedLockSafe;
    Sched_SetThreadWaitingOn(id, 0);
    Sched_SetThreadActive(id, 1);
    Sched_ReleaseSchedLockSafe(irq);
  end;
end;

function SyscallHandler(currentRsp: QWord): QWord; cdecl; public name 'SyscallHandler';
var
  ctx: PQWord;
  syscallId, currentTicks: QWord;
  id: Integer;
  caps: QWord;
  switched: Boolean;       { True once `switchedRsp` holds a real new RSP. }
  switchedRsp: QWord;
  irq: Boolean;
  receiverId, msgType, targetId: Cardinal;
  outMsg: PByte;
  rType, rSender: Cardinal;
  rPayload: QWord;
  outPtr: QWord;
  i: Integer;
  foundId: Int64;
  targetName: PWord;
  pidArg: QWord;
  ticksToSleep: QWord;
  targetPid: Cardinal;
  numPages, targetVAddr, myVAddr: QWord;
  hwType: Cardinal;
  tmpId: Integer;
begin
  { Syscall handling runs with interrupts off: a context switch in the middle
    of page-table edits would leave CR3 and the thread's address space
    disagreeing. Nor may it call Yield (INT 0x81): that would nest a ring-0
    interrupt frame inside the 5-word syscall frame and #GP on IRETQ. Blocking
    syscalls switch directly with Sched_SwitchTask instead. }
  switched := False;
  switchedRsp := currentRsp;

  if (currentRsp = 0) or (currentRsp < $1000) then
  begin
    SyscallHandler := currentRsp;
    Exit;
  end;

  ctx := PQWord(Pointer(currentRsp));
  syscallId := Ctx_GetNumber(ctx);
  id := Sched_GetCurrentThreadId;

  if (Sched_GetThreads = nil) or (id < 0) or (id >= Sched_GetThreadCount) then
  begin
    Ctx_SetRet(ctx, 0);
    SyscallHandler := currentRsp;
    Exit;
  end;

  caps := Sched_GetThreadCaps(id);

  { A jailed process that has been caught misbehaving still gets "answers",
    but nothing real: this is the phantom sandbox. }
  if (Sched_GetThreadJailed(id) = 1) and (Sched_GetThreadPhantomDead(id) = 1) then
  begin
    if syscallId = 0 then
    begin
      Sched_TerminateCurrentTask;
      SyscallHandler := currentRsp;
      Exit;
    end;
    if (syscallId = 6) or (syscallId = 99) then
    begin
      Ctx_SetRet(ctx, QWord($0000DEADBEEF0000) or QWord($0000FEEBDEAD0000));
      SyscallHandler := currentRsp;
      Exit;
    end;
    Ctx_SetRet(ctx, 1);
    SyscallHandler := Sched_SwitchTask(currentRsp);
    Exit;
  end;

  if Sched_GetThreadJailed(id) = 1 then
  begin
    if (syscallId = 7) or (syscallId = 91) or (syscallId = 93) then
    begin
      Sched_SetThreadPhantomDead(id, 1);
      Ctx_SetRet(ctx, 1);
      SyscallHandler := currentRsp;
      Exit;
    end;
    if (syscallId = 6) and (Ctx_GetArg(ctx, 1) > 256) then
    begin
      Sched_SetThreadPhantomDead(id, 1);
      Ctx_SetRet(ctx, QWord($0000DEADBEEF0000) and QWord($0000FEEBDEAD0000));
      SyscallHandler := currentRsp;
      Exit;
    end;
  end;

  currentTicks := Sched_GetSystemTicks;

  case syscallId of
    { 0: exit }
    0: Sched_TerminateCurrentTask;

    { 1: print a user string }
    1:
      begin
        if (Ctx_GetArg(ctx, 1) = 0) or (not UserPtrOk(Ctx_GetArg(ctx, 1))) then
          Ctx_SetRet(ctx, 0)
        else
          Ctx_SetRet(ctx, Disp_Print(id, PWord(Ctx_GetArg(ctx, 1))));
      end;

    { 2: draw pixel }
    2: Ctx_SetRet(ctx, Disp_DrawPixel(id, Ctx_GetArg(ctx, 1), Ctx_GetArg(ctx, 2), Ctx_GetArg(ctx, 3)));

    { 3: clear screen }
    3: Ctx_SetRet(ctx, Disp_ClearScreen(id, Ctx_GetArg(ctx, 1)));

    { 5: send IPC }
    5:
      begin
        if SendChecked(id, caps, Cardinal(Ctx_GetArg(ctx, 1)), Cardinal(Ctx_GetArg(ctx, 2)),
             Ctx_GetArg(ctx, 3), 0) <> 0 then
          Ctx_SetRet(ctx, 1)       { sent (or a jailed sender, silently dropped) }
        else
          Ctx_SetRet(ctx, 0);      { refused, or queue full: the caller retries }
      end;

    { 6: allocate heap pages }
    6: Ctx_SetRet(ctx, Disp_AllocateHeap(id, Ctx_GetArg(ctx, 1), (caps and CAP_BIGMEM) <> 0));

    { 7: grant an I/O port }
    7:
      begin
        Disp_GrantPortAccess(Word(Ctx_GetArg(ctx, 1)), id, (caps and CAP_IOPORT) <> 0);
        Ctx_SetRet(ctx, 1);
      end;

    { 8: non-blocking receive into a user Message }
    8:
      begin
        if (Ctx_GetArg(ctx, 1) = 0) or (not IsUserRange(Ctx_GetArg(ctx, 1), 24, True)) then
          Ctx_SetRet(ctx, 0)
        else
        begin
          outMsg := PByte(Ctx_GetArg(ctx, 1));
          rType := 0; rSender := 0; rPayload := 0;
          if IpcK_ReceiveForRaw(Cardinal(id), rType, rSender, rPayload) then
          begin
            PCardinal(outMsg + 0)^ := rType;
            PCardinal(outMsg + 4)^ := rSender;
            PCardinal(outMsg + 8)^ := Cardinal(id);
            PQWord(outMsg + 16)^ := rPayload;
            Ctx_SetRet(ctx, 1);
          end
          else
            Ctx_SetRet(ctx, 0);
        end;
      end;

    { 10: process info }
    10:
      begin
        targetId := Cardinal(Ctx_GetArg(ctx, 1));
        outPtr := Ctx_GetArg(ctx, 2);
        if (not IsUserRange(outPtr, 55, True)) or (targetId >= Cardinal(Sched_GetThreadCount)) then
          Ctx_SetRet(ctx, 0)
        else
        begin
          irq := Sched_AcquireSchedLockSafe;
          FillProcessInfo(PByte(outPtr), targetId, ((caps and CAP_PROCINFO) <> 0) or (targetId = Cardinal(id)));
          Sched_ReleaseSchedLockSafe(irq);
          Ctx_SetRet(ctx, 1);
        end;
      end;

    { 11: ACPI RSDP }
    11: Ctx_SetRet(ctx, kstate_AcpiRsdp);

    { 12: map physical memory }
    12: Disp_MapPhysicalMemory(id, (caps and CAP_MMIO) <> 0, ctx);

    { 102: DMA buffer for a driver daemon; physical address in the second result }
    102: Disp_AllocDma(id, (caps and CAP_DMA) <> 0, ctx);

    { 103: free pages of the caller's own memory }
    103: Disp_FreeMem(id, ctx);

    { 105: IpcCall(receiver, type, payload): send, then block until the receiver
      answers with 106 or CALL_TIMEOUT_MS passes. Returns 1 once queued (the
      outcome is read with 107), 0 if refused. }
    105:
      begin
        if SendChecked(id, caps, Cardinal(Ctx_GetArg(ctx, 1)), Cardinal(Ctx_GetArg(ctx, 2)),
             Ctx_GetArg(ctx, 3), currentTicks + MsToTicks(CALL_TIMEOUT_MS)) = 1 then
        begin
          Ctx_SetRet(ctx, 1);
          switchedRsp := Sched_SwitchTask(currentRsp);
          switched := True;
        end
        else
          Ctx_SetRet(ctx, 0);
      end;

    { 106: IpcReply(client, value). Only the thread the client called may
      answer it: the kernel recorded that when the call was made. }
    106:
      begin
        targetId := Cardinal(Ctx_GetArg(ctx, 1));
        Ctx_SetRet(ctx, 0);
        if targetId < Cardinal(Sched_GetThreadCount) then
        begin
          irq := Sched_AcquireSchedLockSafe;
          if (Sched_GetThreadWaitingOn(Integer(targetId)) = Cardinal(id) + 1) and
             (Sched_GetThreadActive(Integer(targetId)) = 2) then
          begin
            Sched_SetThreadReply(Integer(targetId), Ctx_GetArg(ctx, 2));
            Sched_SetThreadWaitingOn(Integer(targetId), 0);
            Sched_SetThreadActive(Integer(targetId), 1);
            Ctx_SetRet(ctx, 1);
          end;
          Sched_ReleaseSchedLockSafe(irq);
        end;
      end;

    { 107: outcome of the last 105: 1 and the answer (second result), or 0 on timeout. }
    107:
      begin
        if Sched_GetThreadWaitingOn(id) <> 0 then
        begin
          Sched_SetThreadWaitingOn(id, 0);
          Ctx_SetRet(ctx, 0);
          Ctx_SetRet2(ctx, 0);
        end
        else
        begin
          Ctx_SetRet(ctx, 1);
          Ctx_SetRet2(ctx, Sched_GetThreadReply(id));
        end;
      end;

    { 104: keep only the given rights (a thread can shed rights, never gain) }
    104:
      begin
        Sched_SetThreadCaps(id, caps and Ctx_GetArg(ctx, 1));
        Ctx_SetRet(ctx, caps and Ctx_GetArg(ctx, 1));
      end;

    { 112: raise a thread to root for one command (auth server only). The
      target must be blocked in a call to the caller, so a thread can only be
      raised while it is waiting for the auth server's answer. }
    112:
      begin
        Ctx_SetRet(ctx, 0);
        tmpId := Integer(Ctx_GetArg(ctx, 1));
        if ((caps and CAP_AUTHORITY) <> 0) and (tmpId >= 0) and (tmpId < Sched_GetThreadCount)
           and (Sched_GetThreadWaitingOn(tmpId) = Cardinal(id) + 1) then
        begin
          Sched_SetThreadElevated(tmpId, 1);
          Sched_SetThreadUID(tmpId, 0);
          Sched_SetThreadGID(tmpId, 0);
          Sched_SetThreadCaps(tmpId, CAPS_ALL);
          Ctx_SetRet(ctx, 1);
        end;
      end;

    { 113: give the raised rights back: (uid, gid, caps) }
    113:
      begin
        Ctx_SetRet(ctx, 0);
        if Sched_GetThreadElevated(id) <> 0 then
        begin
          Sched_SetThreadElevated(id, 0);
          Sched_SetThreadUID(id, Cardinal(Ctx_GetArg(ctx, 1)));
          Sched_SetThreadGID(id, Cardinal(Ctx_GetArg(ctx, 2)));
          Sched_SetThreadCaps(id, Ctx_GetArg(ctx, 3) and CAPS_ALL);
          Ctx_SetRet(ctx, 1);
        end;
      end;

    { 13: hardware report }
    13:
      begin
        hwType := Cardinal(Ctx_GetArg(ctx, 1));
        if (caps and CAP_HWINFO) = 0 then
        begin
          Sched_SetThreadPhantomDead(id, 1);
          Ctx_SetRet(ctx, 0);
        end
        else
          Ctx_SetRet(ctx, Disp_HardwareReport(hwType, Ctx_GetArg(ctx, 2), True));
      end;

    { 14: PID by name }
    14:
      begin
        { Names are at most 16 bytes; 64 characters is generous. }
        if not IsUserString(Ctx_GetArg(ctx, 1), 64) then
          Ctx_SetRet(ctx, QWord(-1))
        else
        begin
          targetName := PWord(Ctx_GetArg(ctx, 1));
          foundId := -1;
          irq := Sched_AcquireSchedLockSafe;
          for i := 1 to Sched_GetThreadCount - 1 do
            if Sched_GetThreadActive(i) <> 0 then
              if StrEqWideBytes(targetName, Sched_GetThreadName(i)) <> 0 then
              begin
                foundId := i;
                Break;
              end;
          Sched_ReleaseSchedLockSafe(irq);
          Ctx_SetRet(ctx, QWord(foundId));
        end;
      end;

    { 50: map the framebuffer }
    50: Disp_MapFramebuffer(id, (caps and CAP_FRAMEBUFFER) <> 0, ctx);

    { 51: framebuffer geometry }
    51: Ctx_SetRet(ctx, Disp_FramebufferDims(PQWord(Ctx_GetArg(ctx, 1)),
          PQWord(Ctx_GetArg(ctx, 2)), PQWord(Ctx_GetArg(ctx, 3))));

    { 52: redirect terminal output }
    52:
      if (caps and CAP_FRAMEBUFFER) = 0 then
      begin
        Sched_SetThreadPhantomDead(id, 1);
        Ctx_SetRet(ctx, 0);
      end
      else
        Ctx_SetRet(ctx, Disp_RedirectFramebuffer(Ctx_GetArg(ctx, 1), Cardinal(Ctx_GetArg(ctx, 2)),
          Cardinal(Ctx_GetArg(ctx, 3)), Cardinal(Ctx_GetArg(ctx, 4)), True));

    { 88: kernel builtin shell }
    { 108-111: what a shell needs from the kernel (proc_syscalls.pas) }
    108: Proc_SysInfo(Cardinal(Ctx_GetArg(ctx, 1)), currentTicks, ctx);
    109: Proc_Spawn(id, caps, ctx);
    110: Proc_Power(id, Cardinal(Ctx_GetArg(ctx, 1)), caps, ctx);
    111: Proc_Logout(id, ctx);

    { 89: my UID }
    89: Ctx_SetRet(ctx, Sched_GetThreadUID(id));

    { 90: UID of a thread }
    90:
      begin
        pidArg := Ctx_GetArg(ctx, 1);
        if Cardinal(pidArg) < Cardinal(Sched_GetThreadCount) then
          Ctx_SetRet(ctx, Sched_GetThreadUID(Integer(Cardinal(pidArg))))
        else
          Ctx_SetRet(ctx, 9999);
      end;

    { 91: set UID (traps untrusted callers) }
    91: Ctx_SetRet(ctx, Disp_SetUID(id, Cardinal(Ctx_GetArg(ctx, 1))));

    { 92: GID of a thread }
    92:
      begin
        pidArg := Ctx_GetArg(ctx, 1);
        if Cardinal(pidArg) = $FFFFFFFF then
          Ctx_SetRet(ctx, Sched_GetThreadGID(id))   { all ones = myself }
        else if Cardinal(pidArg) < Cardinal(Sched_GetThreadCount) then
          Ctx_SetRet(ctx, Sched_GetThreadGID(Integer(Cardinal(pidArg))))
        else
          Ctx_SetRet(ctx, 9999);
      end;

    { 93: set GID }
    93: Ctx_SetRet(ctx, Disp_SetGID(id, Cardinal(Ctx_GetArg(ctx, 1))));

    { 96: RTC seconds }
    96: Ctx_SetRet(ctx, Hal_WallClockSeconds);

    { 97: sleep }
    97:
      begin
        ticksToSleep := MsToTicks(Ctx_GetArg(ctx, 1));
        irq := Sched_AcquireSchedLockSafe;
        Sched_SetThreadWakeUpTick(id, currentTicks + ticksToSleep);
        Sched_SetThreadActive(id, 2);
        Sched_ReleaseSchedLockSafe(irq);
        Ctx_SetRet(ctx, 1);
        switchedRsp := Sched_SwitchTask(currentRsp);
        switched := True;
      end;

    { 98: yield }
    98:
      begin
        irq := Sched_AcquireSchedLockSafe;
        { Push VRuntime out so this thread is not picked straight back. }
        Sched_BumpThreadVRuntime(id, 1000);
        Sched_ReleaseSchedLockSafe(irq);
        Ctx_SetRet(ctx, 1);
        switchedRsp := Sched_SwitchTask(currentRsp);
        switched := True;
      end;

    { 99: the window shared by the FAT16 and ATA daemons (sector staging).
      Anything else would let any program read raw disk sectors. }
    99:
      if (caps and (CAP_ATA_RAW or CAP_DMA)) <> 0 then
        Ctx_SetRet(ctx, Disp_GlobalSharedMemory(id))
      else
        Ctx_SetRet(ctx, 0);

    { 115: terminate another thread (the power server, on the way out) }
    115:
      begin
        Ctx_SetRet(ctx, 0);
        tmpId := Integer(Ctx_GetArg(ctx, 1));
        if ((caps and CAP_KILL) <> 0) and (tmpId > 0) and (tmpId <> id) and
           (tmpId < Sched_GetThreadCount) and (Sched_GetThreadPriority(tmpId) <> 99) then
        begin
          irq := Sched_AcquireSchedLockSafe;
          Sched_SetThreadActive(tmpId, 0);
          Sched_SetThreadUID(tmpId, 9999);
          Sched_ReleaseSchedLockSafe(irq);
          Ctx_SetRet(ctx, 1);
        end;
      end;

    { 116: the foreground thread (the only one the keyboard server answers);
      all ones when there is none }
    116:
      begin
        tmpId := Sched_GetForegroundTask;
        if (tmpId >= 0) and (tmpId < Sched_GetThreadCount) and (Sched_GetThreadActive(tmpId) <> 0) then
          Ctx_SetRet(ctx, QWord(tmpId))
        else
          Ctx_SetRet(ctx, $FFFFFFFF);
      end;

    { 114: serial number of the process in a thread slot (0 = none). A slot id
      is reused; the serial is not, so (id, serial) names one process. }
    114:
      begin
        pidArg := Ctx_GetArg(ctx, 1);
        if Cardinal(pidArg) < Cardinal(Sched_GetThreadCount) then
          Ctx_SetRet(ctx, Sched_GetThreadSerial(Integer(Cardinal(pidArg))))
        else
          Ctx_SetRet(ctx, 0);
      end;

    { 100: wait for an IPC message (sleeps two ticks if none) }
    100:
      begin
        irq := Sched_AcquireSchedLockSafe;
        if IpcK_HasMessageFor(Cardinal(id)) then
        begin
          Sched_ReleaseSchedLockSafe(irq);
          Ctx_SetRet(ctx, 1);
        end
        else
        begin
          Sched_SetThreadActive(id, 2);
          Sched_SetThreadWakeUpTick(id, currentTicks + 2);
          Sched_ReleaseSchedLockSafe(irq);
          Ctx_SetRet(ctx, 1);
          switchedRsp := Sched_SwitchTask(currentRsp);
          switched := True;
        end;
      end;

    { 101: shared-memory pipeline to another process; the second result,
      the address in the target's space, is the second result. }
    101:
      begin
        targetPid := Cardinal(Ctx_GetArg(ctx, 1));
        numPages := Ctx_GetArg(ctx, 2);
        targetVAddr := 0;
        myVAddr := Disp_SharedMemoryPipeline(id, Integer(targetPid), numPages, @targetVAddr);
        if myVAddr = 0 then
        begin
          Ctx_SetRet(ctx, 0);
          Ctx_SetRet2(ctx, 0);
        end
        else
        begin
          Ctx_SetRet(ctx, myVAddr);
          Ctx_SetRet2(ctx, targetVAddr);
        end;
      end;

    { 117: the console server takes the text screen }
    117:
      if (caps and CAP_CONSOLE) = 0 then
        Ctx_SetRet(ctx, 0)
      else
        Disp_ConsoleAttach(id, ctx);

    { 399: reset the text cursor }
    399:
      begin
        Disp_ResetCursor;
        Ctx_SetRet(ctx, 1);
      end;
  else
    begin
      Con_SetColor($00FF0000);
      Con_Print(W('[!] Invalid call! Error Code: '));
      Con_PrintDec(syscallId);
      Con_Print(W(#13#10));
    end;
  end;

  if switched then SyscallHandler := switchedRsp
  else SyscallHandler := currentRsp;
end;

end.
