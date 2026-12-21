{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: proc_syscalls - what a shell needs from the kernel, as typed calls.

  The kernel no longer parses command lines. The shell (a Ring-3 program)
  does that itself and asks for exactly four things:

    108 SysInfo(kind)   free memory, uptime
    109 Spawn(name, image, len, f)  start a program from an image in the caller's
                        memory (f bit 0: background)
    110 Power(op)       shut down or reboot (needs CAP_POWER)
    111 Logout          end the session and bring the login screen back
  =========================================================================
}
unit proc_syscalls;

{$mode objfpc}
{$h+}
{$inline on}
{$TYPEINFO OFF}
{$PACKRECORDS C}

interface

const
  SYSINFO_FREE_MB   = 0;   { result: free memory in MiB }
  SYSINFO_UPTIME_MS = 1;   { result: milliseconds since boot }

{ Each procedure sets the syscall return value itself (Ctx_SetRet). }
procedure Proc_SysInfo(kind: Cardinal; currentTicks: QWord; ctx: PQWord);
procedure Proc_Spawn(id: Integer; callerCaps: QWord; ctx: PQWord);
procedure Proc_Power(id: Integer; op: Cardinal; callerCaps: QWord; ctx: PQWord);
procedure Proc_Logout(id: Integer; ctx: PQWord);

implementation

uses libc, arch_interface, console, kstring, kheap, pmm, scheduler, uvm, syscall_security,
  syscall_impl, syscall_core, arch_hal, kstate, boot_bundle, program_loader, power, pci, terminal, caps;

const
  MAX_IMAGE_BYTES = 1024 * 1024;

procedure Say(const msg: AnsiString);
begin
  Con_Print(W(msg));
end;

procedure SayRed(const msg: AnsiString);
begin
  Con_SetColor($00FF0000);
  Con_Print(W(msg));
end;

{ The program image arrives in the caller's memory: the caller read the file
  itself, through the file server and under its own account, so the kernel
  never touches a disk. The child inherits the caller's rights, never more. }
procedure HandleRunOrDaemon(id: Integer; arg: PWord; image: QWord; imageLen: QWord;
  isDaemon: Boolean; ctx: PQWord);
var
  rawData: PByte;
  isJailed: Boolean;
  i: QWord;
begin
  Ctx_SetRet(ctx, 0);
  if (image = 0) or (imageLen = 0) or (imageLen > MAX_IMAGE_BYTES) or
     (not Uvm_UserRangeOk(Sched_GetThreadAddrSpaceRaw(id), image, imageLen, False)) then Exit;

  rawData := Kheap_Alloc(imageLen, 1, False);
  if rawData = nil then
  begin
    SayRed('[!] Kernel: Execute failed! Out of memory.'#13#10);
    Exit;
  end;
  if not Uvm_CopyIn(Sched_GetThreadAddrSpaceRaw(id), rawData, image, imageLen) then
  begin
    Kheap_Release(rawData);
    Exit;
  end;

  if not Program_IsRunnable(rawData, imageLen) then
  begin
    SayRed('[!] Kernel FATAL: Not a program for this machine!'#13#10);
    Kheap_Release(rawData);
    Exit;
  end;

  Con_SetColor($00FFFF00);
  isJailed := (Sched_GetThreadUID(id) <> 0) or (Sched_GetThreadGID(id) <> 0);
  if isJailed then
  begin
    Con_SetColor($00FF00FF);
    Say('[!] ZERO TRUST: Untrusted App detected! Jailing in Phantom Sandbox...'#13#10);
  end;

  Program_LoadAndRun(rawData, imageLen, isDaemon, isJailed, False, CAPS_INHERIT, arg, 1);

  if isDaemon then Con_SetColor($0000FF00);
  Ctx_SetRet(ctx, 1);
end;

procedure HandleLogout(id: Integer; ctx: PQWord);
var
  currentUid, fileSize: Cardinal;
  rawData: PByte;
  irq: Boolean;
  i: Integer;
begin
  currentUid := Sched_GetThreadUID(id);
  Con_SetColor($00FFFF00);
  Say(#13#10'[*] Saving session... Logging out...'#13#10);

  fileSize := 0;
  Arch_EnableInterrupts;

  { The login program comes from the boot bundle, which the boot loader
    verified; it does not depend on the disk. }
  rawData := Bundle_Load(W('SYSLOGON.EXE'), @fileSize);
  if (rawData <> nil) and Program_IsRunnable(rawData, fileSize) then
    Program_LoadAndRun(rawData, fileSize, False, False, True, CAPS_ALL, W('SYSLOGON.EXE'), 1)
  else
  begin
    SayRed('[!] FATAL: Cannot find SYSLOGON.EXE! System Halt!'#13#10);
    if rawData <> nil then Kheap_Release(rawData);
    while True do Arch_Halt;
  end;

  if currentUid <> 0 then
  begin
    { Take down everything the logging-out user still has running. }
    irq := Sched_AcquireSchedLockSafe;
    for i := 1 to Sched_GetThreadCount - 1 do
      if (i <> id) and (Sched_GetThreadActive(i) = 1) and (Sched_GetThreadUID(i) = currentUid) then
      begin
        Sched_SetThreadActive(i, 0);
        Sched_SetThreadUID(i, 9999);
      end;
    Sched_ReleaseSchedLockSafe(irq);
  end;
  Sched_TerminateCurrentTask;
end;


procedure Proc_SysInfo(kind: Cardinal; currentTicks: QWord; ctx: PQWord);
begin
  Ctx_SetRet(ctx, 0);
  case kind of
    SYSINFO_FREE_MB:
      Ctx_SetRet(ctx, PMM_GetFreePages * 4096 div (1024 * 1024));
    SYSINFO_UPTIME_MS:
      { currentTicks counts timer ticks, not milliseconds. }
      Ctx_SetRet(ctx, currentTicks * 1000 div Hal_TickFrequency);
  end;
end;

procedure Proc_Spawn(id: Integer; callerCaps: QWord; ctx: PQWord);
var
  namePtr, image, imageLen, flags: QWord;
  name: array[0..255] of Word;
  i: Integer;
  isDaemon: Boolean;
begin
  namePtr := Ctx_GetArg(ctx, 1);
  image := Ctx_GetArg(ctx, 2);
  imageLen := Ctx_GetArg(ctx, 3);
  flags := Ctx_GetArg(ctx, 4);
  Ctx_SetRet(ctx, 0);
  if (namePtr = 0) or
     (not Uvm_CopyWString(Sched_GetThreadAddrSpaceRaw(id), @name[0], namePtr, 255)) then Exit;
  i := 0;
  while name[i] <> 0 do Inc(i);
  if i = 0 then Exit;

  isDaemon := (flags and 1) <> 0;
  if isDaemon and ((callerCaps and CAP_SPAWN_DAEMON) = 0) then
  begin
    SayRed('[!] Permission Denied: Only Root can spawn Daemons!'#13#10);
    Con_SetColor($00FFFFFF);
    Exit;
  end;
  HandleRunOrDaemon(id, @name[0], image, imageLen, isDaemon, ctx);
  Con_SetColor($00FFFFFF);
end;

{ op 0 shut down, 1 reboot: forwarded to the power server, which sequences it.
  op 2 / 3: the final power-off / reset, accepted only from the power server. }
procedure Proc_Power(id: Integer; op: Cardinal; callerCaps: QWord; ctx: PQWord);
begin
  Ctx_SetRet(ctx, 0);
  if (callerCaps and CAP_POWER) = 0 then
  begin
    SayRed('[!] Permission Denied: Only Root can shut down or reboot the system!'#13#10);
    Con_SetColor($00FFFFFF);
    Exit;
  end;
  case op of
    0, 1:
      begin
        { No server (not started yet, or died): do the final act directly. }
        if not Power_Request(op = 0) then Power_Final(op = 0)
        else Ctx_SetRet(ctx, 1);
      end;
    2, 3:
      if (kstate_PowerDaemonId <> 0) and (Cardinal(id) = kstate_PowerDaemonId) then
        Power_Final(op = 2);
  end;
end;

procedure Proc_Logout(id: Integer; ctx: PQWord);
begin
  HandleLogout(id, ctx);
end;

end.
