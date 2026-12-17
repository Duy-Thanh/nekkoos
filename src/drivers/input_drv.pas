{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: input_drv - which thread serves the mouse (the keyboard table is in scancode.pas).
  PORTED FROM: src/drivers/x86-legacy/KeyboardDriver.cs, MouseDriver.cs and
  the packet assembly that lived in InterruptHandlers.cs.

  The keyboard ISR only forwards raw scancodes into the IPC mailbox. The
  syscall layer translates them to characters here when a program asks for
  one, so modifier state is tracked at read time, not interrupt time.
  =========================================================================
}
unit input_drv;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ The mouse is served by a Ring-3 daemon once it announces itself. }
function  Mouse_GetUseDaemon: Boolean;
procedure Mouse_SetUseDaemon(v: Boolean);
function  Mouse_GetDaemonId: Cardinal;
procedure Mouse_SetDaemonId(v: Cardinal);

implementation

var

  MouseUseDaemon: Boolean = False;
  MouseDaemonId: Cardinal = 0;

function  Mouse_GetUseDaemon: Boolean;
begin
  Mouse_GetUseDaemon := MouseUseDaemon;
end;

procedure Mouse_SetUseDaemon(v: Boolean);
begin
  MouseUseDaemon := v;
end;

function  Mouse_GetDaemonId: Cardinal;
begin
  Mouse_GetDaemonId := MouseDaemonId;
end;

procedure Mouse_SetDaemonId(v: Cardinal);
begin
  MouseDaemonId := v;
end;

{ ── cdecl exports for the C# glue ── }

function Mouse_GetUseDaemon_Pas: Byte; cdecl; public name 'Mouse_GetUseDaemon_Pas';
begin
  Mouse_GetUseDaemon_Pas := Ord(MouseUseDaemon);
end;

procedure Mouse_SetUseDaemon_Pas(v: Byte); cdecl; public name 'Mouse_SetUseDaemon_Pas';
begin
  MouseUseDaemon := v <> 0;
end;

function Mouse_GetDaemonId_Pas: Cardinal; cdecl; public name 'Mouse_GetDaemonId_Pas';
begin
  Mouse_GetDaemonId_Pas := MouseDaemonId;
end;

procedure Mouse_SetDaemonId_Pas(v: Cardinal); cdecl; public name 'Mouse_SetDaemonId_Pas';
begin
  MouseDaemonId := v;
end;

end.
