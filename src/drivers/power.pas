{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: power - the kernel's part of shutting down.

  The sequencing (ask every program to leave, wait, stop the ATA daemon last,
  let the ACPI daemon cut the power) is policy and lives in the Ring-3 power
  server, power_app.pas. The kernel only:
    - forwards a request to that server (Power_Request), and
    - performs the final act when the server has finished, or when there is
      no server (Power_Final): stop the other cores, then power off or reset
      through the HAL.
  =========================================================================
}
unit power;
{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}
interface

{ Ask the power server to shut down (True) or reboot (False). Returns False
  when there is no server, in which case the caller uses Power_Final. }
function  Power_Request(isShutdown: Boolean): Boolean;
{ Stop the other cores and cut the power / reset. Does not return. }
procedure Power_Final(isShutdown: Boolean);
procedure Power_HardReboot;
procedure Power_LegacyReboot;

const
  { Kernel -> power server. The sender field is the kernel (0); the server
    accepts nothing else. }
  POWER_MSG_SHUTDOWN = $B101;
  POWER_MSG_REBOOT   = $B102;

implementation

uses arch_interface, io, kstring, terminal, kstate, ipc_kernel, arch_hal;

procedure HAL_Reboot; cdecl; external name 'HAL_Reboot';
procedure HAL_Shutdown; cdecl; external name 'HAL_Shutdown';

function Power_Request(isShutdown: Boolean): Boolean;
var
  code: Cardinal;
begin
  Power_Request := False;
  if kstate_PowerDaemonId = 0 then Exit;
  if isShutdown then code := POWER_MSG_SHUTDOWN else code := POWER_MSG_REBOOT;
  Power_Request := IpcK_Send(code, 0, kstate_PowerDaemonId, 0);
end;

procedure Power_Final(isShutdown: Boolean);
begin
  Io_Cli;
  Hal_FreezeOtherCores;
  { The console server cannot run any more: show the last line ourselves. }
  Terminal_SetSink_Pas(nil, 0);
  Terminal_SetColor_Pas($00FFFF00);
  if isShutdown then
    Terminal_Print_Pas(W(#13#10'   [*] Powering off through the platform firmware.'#13#10))
  else
    Terminal_Print_Pas(W(#13#10'   [*] Resetting through the platform firmware.'#13#10));
  if isShutdown then
    HAL_Shutdown
  else
  begin
    Power_HardReboot;
    while True do Io_Hlt;
  end;
end;

procedure Power_HardReboot;
begin
  HAL_Reboot;
end;

procedure Power_LegacyReboot;
begin
  HAL_Reboot;
end;

procedure Power_HardReboot_Pas; cdecl; public name 'Power_HardReboot_Pas';
begin
  Power_HardReboot;
end;

procedure Power_LegacyReboot_Pas; cdecl; public name 'Power_LegacyReboot_Pas';
begin
  Power_LegacyReboot;
end;

end.
