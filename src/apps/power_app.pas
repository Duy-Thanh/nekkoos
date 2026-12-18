{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: power_app - the power server: sequences shutdown and reboot.

  The kernel forwards a request (messages from the kernel itself, sender 0,
  and nobody else) after checking that the caller holds CAP_POWER. This
  server then:
    1. asks every ordinary program to exit (0xDEAD);
    2. waits for them, then terminates the stubborn ones (CAP_KILL);
    3. stops the ATA daemon last, because FAT16 and the others need it to
       flush;
    4. hands the real power-off / reset to the ACPI daemon;
    5. if that did not happen, asks the kernel for the final act (op 2/3).
  Each step exists because skipping it once lost data.
  =========================================================================
}
unit power_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

const
  POWER_MSG_SHUTDOWN = $B101;
  POWER_MSG_REBOOT   = $B102;
  IPC_SHUTDOWN       = $DEAD;
  IPC_REBOOT         = $BEEF;

  EXIT_WAIT_MS = 5000;
  ATA_WAIT_MS  = 1000;
  ACPI_WAIT_MS = 3000;

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

var
  Info: array[0..63] of Byte;
  SelfId, AcpiId, AtaId, ConsoleId: LongInt;

{ Fills Info; False past the last thread slot. }
function Query(tid: LongInt): Boolean;
begin
  Query := App_GetProcessInfoRaw(Cardinal(tid), @Info[0]) = 1;
end;

function Alive(tid: LongInt): Boolean;
begin
  Alive := Query(tid) and (Info[12] <> 0);
end;

function Ordinary(tid: LongInt): Boolean;
begin
  { Only real processes have a serial; the kernel's own threads (the boot
    thread, the idle tasks) have none and are not ours to stop. }
  Ordinary := Alive(tid) and (tid <> SelfId) and (tid <> AcpiId) and (tid <> AtaId)
              and (tid <> ConsoleId)   { it must outlive the others to show their goodbyes }
              and (App_ThreadSerial(Cardinal(tid)) <> 0);
end;

function AnyOrdinaryLeft: Boolean;
var i: LongInt;
begin
  AnyOrdinaryLeft := False;
  i := 1;
  while Query(i) do
  begin
    if Ordinary(i) then begin AnyOrdinaryLeft := True; Exit; end;
    Inc(i);
  end;
end;

procedure WaitUntilGone(tid: LongInt; ms: QWord);
var deadline: QWord;
begin
  deadline := App_SysInfo(1) + ms;
  while Alive(tid) and (App_SysInfo(1) < deadline) do App_Sleep(10);
end;

procedure Stop(isShutdown: Boolean);
var
  i: LongInt;
  deadline: QWord;
  code: Cardinal;
begin
  App_Clear($00000000);
  if isShutdown then
  begin
    App_Print(W(#13#10#13#10'   [*] INITIATING GRACEFUL SHUTDOWN...'#13#10));
    code := IPC_SHUTDOWN;
  end
  else
  begin
    App_Print(W(#13#10#13#10'   [*] INITIATING GRACEFUL REBOOT SEQUENCE...'#13#10));
    code := IPC_REBOOT;
  end;

  SelfId := App_GetPIDByName(W('POWER.EXE'));
  AcpiId := App_GetPIDByName(W('ACPI.EXE'));
  ConsoleId := App_GetPIDByName(W('CONSOLE.EXE'));
  AtaId  := App_GetPIDByName(W('ATA.EXE'));

  { 1. Ask everyone else to leave. }
  i := 1;
  while Query(i) do
  begin
    if Ordinary(i) then App_SendIPC(Cardinal(i), IPC_SHUTDOWN, 0);
    Inc(i);
  end;

  { 2. Wait for them; terminate the holdouts. }
  deadline := App_SysInfo(1) + EXIT_WAIT_MS;
  while AnyOrdinaryLeft and (App_SysInfo(1) < deadline) do App_Sleep(20);
  i := 1;
  while Query(i) do
  begin
    if Ordinary(i) then App_Terminate(Cardinal(i));
    Inc(i);
  end;

  { 3. The ATA daemon last. It flushes the drive's cache before it exits. }
  if AtaId >= 0 then
  begin
    App_SendIPC(Cardinal(AtaId), IPC_SHUTDOWN, 0);
    WaitUntilGone(AtaId, ATA_WAIT_MS);
  end;

  { 4. The ACPI daemon does the real power-off / reset. }
  if AcpiId >= 0 then
  begin
    if isShutdown then
      App_Print(W('   [*] Delegating Hardware Power-off to ACPI Daemon...'#13#10))
    else
      App_Print(W('   [*] Delegating Hardware Reboot to ACPI Daemon...'#13#10));
    App_SendIPC(Cardinal(AcpiId), code, 0);
    deadline := App_SysInfo(1) + ACPI_WAIT_MS;
    while App_SysInfo(1) < deadline do App_Sleep(50);
    App_Print(W(#13#10'   [!!!] FATAL: ACPI DAEMON FAILED TO CHANGE THE POWER STATE! SYSTEM HALTED!'#13#10));
  end;

  { 5. The kernel stops the other cores and uses the platform's own way. }
  if isShutdown then App_Power(2) else App_Power(3);
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
begin
  AppApi_Init;
  while True do
  begin
    if App_ReceiveIPC(@m) = 1 then
    begin
      { Only the kernel (thread 0) may start this; it has checked CAP_POWER. }
      if m.Sender = 0 then
      begin
        if m.MsgType = POWER_MSG_SHUTDOWN then Stop(True)
        else if m.MsgType = POWER_MSG_REBOOT then Stop(False);
      end;
    end
    else
      App_WaitIPC;
  end;
end;

end.
