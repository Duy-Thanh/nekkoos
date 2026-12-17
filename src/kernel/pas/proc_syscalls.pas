{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: proc_syscalls - what a shell needs from the kernel, as typed calls.

  The kernel no longer parses command lines. The shell (a Ring-3 program)
  does that itself and asks for exactly four things:

    108 SysInfo(kind)   free memory, uptime, platform scans, architecture
    109 Spawn(name, f)  start a program from the volume (f bit 0: background)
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
  SYSINFO_PCI_SCAN  = 2;   { prints the PCI device list on the console }
  SYSINFO_DATE      = 3;   { prints the hardware clock on the console }

{ Each procedure sets the syscall return value itself (Ctx_SetRet). }
procedure Proc_SysInfo(kind: Cardinal; currentTicks: QWord; ctx: PQWord);
procedure Proc_Spawn(id: Integer; callerCaps: QWord; ctx: PQWord);
procedure Proc_Power(op: Cardinal; callerCaps: QWord; ctx: PQWord);
procedure Proc_Logout(id: Integer; ctx: PQWord);

implementation

uses libc, arch_interface, console, kstring, heap, pmm, scheduler, syscall_security,
  syscall_impl, syscall_core, arch_hal, fat16_kernel, program_loader, power, pci, terminal, caps;

procedure Say(const msg: AnsiString);
begin
  Con_Print(W(msg));
end;

procedure SayRed(const msg: AnsiString);
begin
  Con_SetColor($00FF0000);
  Con_Print(W(msg));
end;

procedure HandleRunOrDaemon(id: Integer; arg: PWord; argLen: Word; isDaemon: Boolean; ctx: PQWord);
var
  fileSize: Cardinal;
  rawData: PByte;
  isJailed: Boolean;
begin
  if (argLen = 0) or (arg[0] = 0) then
  begin
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  fileSize := 0;
  Arch_EnableInterrupts;
  rawData := Fat16K_ReadFile(arg, @fileSize, id);

  if rawData = nil then
  begin
    SayRed('[!] Kernel: Execute failed! File not found or OOM: ');
    Con_Print(arg);
    Say(#13#10);
    Exit;
  end;

  if not Program_IsRunnable(rawData, fileSize) then
  begin
    SayRed('[!] Kernel FATAL: Not a program for this machine!'#13#10);
    Heap_Free(rawData);
    Ctx_SetRet(ctx, 0);
    Exit;
  end;

  Con_SetColor($00FFFF00);
  isJailed := (Sched_GetThreadUID(id) <> 0) or (Sched_GetThreadGID(id) <> 0);
  if isJailed then
  begin
    Con_SetColor($00FF00FF);
    Say('[!] ZERO TRUST: Untrusted App detected! Jailing in Phantom Sandbox...'#13#10);
  end;

  Program_LoadAndRun(rawData, fileSize, isDaemon, isJailed, False, CAPS_INHERIT, arg, 1);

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

  { Reload the login program from the volume root. (The C# port of this
    handler read ETC/PASSWD here and then tested it for an MZ header, which
    could never succeed; it was a botched edit of the original, which read
    syslogon.exe.) }
  Fat16K_Cd(W(''), -1);
  rawData := Fat16K_ReadFile(W('syslogon.exe'), @fileSize, id);
  if (rawData <> nil) and Program_IsRunnable(rawData, fileSize) then
    Program_LoadAndRun(rawData, fileSize, False, False, True, CAPS_ALL, W('syslogon.exe'), 1)
  else
  begin
    SayRed('[!] FATAL: Cannot find syslogon.exe! System Halt!'#13#10);
    if rawData <> nil then Heap_Free(rawData);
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
    SYSINFO_PCI_SCAN:
      begin
        Pci_ScanBus;
        Con_SetColor($00FFFFFF);
        Ctx_SetRet(ctx, 1);
      end;
    SYSINFO_DATE:
      begin
        Hal_PrintWallClock;
        Con_SetColor($00FFFFFF);
        Ctx_SetRet(ctx, 1);
      end;
  end;
end;

procedure Proc_Spawn(id: Integer; callerCaps: QWord; ctx: PQWord);
var
  namePtr, flags: QWord;
  name: array[0..255] of Word;
  i: Integer;
  isDaemon: Boolean;
begin
  namePtr := Ctx_GetArg(ctx, 1);
  flags := Ctx_GetArg(ctx, 2);
  Ctx_SetRet(ctx, 0);
  if (namePtr = 0) or (not IsUserString(namePtr, 255)) then Exit;
  i := 0;
  while (i < 255) and (PWord(namePtr)[i] <> 0) do
  begin
    name[i] := PWord(namePtr)[i];
    Inc(i);
  end;
  name[i] := 0;
  if i = 0 then Exit;

  isDaemon := (flags and 1) <> 0;
  if isDaemon and ((callerCaps and CAP_SPAWN_DAEMON) = 0) then
  begin
    SayRed('[!] Permission Denied: Only Root can spawn Daemons!'#13#10);
    Con_SetColor($00FFFFFF);
    Exit;
  end;
  HandleRunOrDaemon(id, @name[0], Word(i), isDaemon, ctx);
  Con_SetColor($00FFFFFF);
end;

procedure Proc_Power(op: Cardinal; callerCaps: QWord; ctx: PQWord);
begin
  Ctx_SetRet(ctx, 0);
  if (callerCaps and CAP_POWER) = 0 then
  begin
    SayRed('[!] Permission Denied: Only Root can shut down or reboot the system!'#13#10);
    Con_SetColor($00FFFFFF);
    Exit;
  end;
  if op = 0 then Power_Shutdown else Power_Reboot;
end;

procedure Proc_Logout(id: Integer; ctx: PQWord);
begin
  HandleLogout(id, ctx);
end;

end.
