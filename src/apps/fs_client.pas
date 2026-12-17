{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: fs_client - what a Ring-3 program needs to use the file server.

  Fs_Spawn reads a program from the volume through the FAT16 daemon, under
  the caller's own account (so the daemon's permission checks apply), and
  hands the image to the kernel (syscall 109). The kernel never reads a disk.
  =========================================================================
}
unit fs_client;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

{ This process's private window shared with the file server (command line,
  request name and response data; see TClientWindow in fat16_app.pas). Set up
  on first use; nil when the server is missing or has no room. }
function Fs_Window: Pointer;

{ Start `name` from the volume. False when it could not be read or started. }
function Fs_Spawn(name: PWord; background: Boolean): Boolean;

implementation

uses app_api, libc, kstring;

const
  OFF_REQ_NAME  = 4096;
  OFF_RESP_DATA = 8192;

  IPC_READ_REQ      = 30;
  IPC_READ_SIZE     = 31;
  IPC_READ_ACK      = 311;
  IPC_READ_CHUNK    = 38;
  IPC_READ_CHUNK_OK = 39;
  IPC_READ_EOF      = 42;

  MAX_IMAGE = 1024 * 1024;

  IPC_OPEN_REQ      = 64;
  IPC_OPEN_RESULT   = 65;
  OPEN_WAIT_MS      = 10000;

var
  Msg: array[0..2] of QWord;
  Window: Pointer = nil;

function Fs_Window: Pointer;
var
  pid: LongInt;
  deadline: QWord;
begin
  if Window <> nil then begin Fs_Window := Window; Exit; end;
  Fs_Window := nil;
  pid := App_GetPIDByName(W('FAT16.EXE'));
  if pid = -1 then Exit;
  App_SendIPC(Cardinal(pid), IPC_OPEN_REQ, 0);
  deadline := App_SysInfo(1) + OPEN_WAIT_MS;
  while App_SysInfo(1) < deadline do
  begin
    if App_ReceiveIPC(@Msg[0]) = 1 then
    begin
      if (App_MsgSender(@Msg[0]) = Cardinal(pid)) and
         (App_MsgType(@Msg[0]) = IPC_OPEN_RESULT) then
      begin
        Window := Pointer(App_MsgPayload(@Msg[0]));
        Fs_Window := Window;
        Exit;
      end;
      Continue;
    end;
    App_WaitIPC;
  end;
end;

function Fs_Spawn(name: PWord; background: Boolean): Boolean;
var
  pid: LongInt;
  shared: PByte;
  buf: PByte;
  pages, size, nextOffset, offset: QWord;
  gap, failed: Boolean;
  i: Integer;
  chunk: PByte;
begin
  Fs_Spawn := False;
  pid := App_GetPIDByName(W('FAT16.EXE'));
  shared := PByte(Fs_Window);
  if (pid = -1) or (shared = nil) then
  begin
    App_Print(W('[!] File server not available.'#10));
    Exit;
  end;

  StrCpyLimited(PWord(shared + OFF_REQ_NAME), name, 255);
  App_SendIPC(Cardinal(pid), IPC_READ_REQ, 0);

  buf := nil; pages := 0; size := 0; nextOffset := 0;
  gap := False; failed := False;
  chunk := shared + OFF_RESP_DATA;

  while True do
  begin
    if App_ReceiveIPC(@Msg[0]) = 1 then
    begin
      if App_MsgSender(@Msg[0]) = Cardinal(pid) then
      begin
        if App_MsgType(@Msg[0]) = IPC_READ_SIZE then
        begin
          size := App_MsgPayload(@Msg[0]);
          if size = 0 then Break;
          if size > MAX_IMAGE then failed := True
          else
          begin
            pages := (size + 4095) div 4096;
            buf := PByte(App_AllocMem(pages));
            if buf = nil then failed := True;
          end;
          App_SendIPC(Cardinal(pid), IPC_READ_ACK, 0);
        end
        else if App_MsgType(@Msg[0]) = IPC_READ_CHUNK then
        begin
          offset := App_MsgPayload(@Msg[0]);
          if (offset <> nextOffset) or failed then
            gap := True
          else
          begin
            for i := 0 to 511 do
              if nextOffset + QWord(i) < size then buf[nextOffset + QWord(i)] := chunk[i];
            nextOffset := nextOffset + 512;
          end;
          App_SendIPC(Cardinal(pid), IPC_READ_CHUNK_OK, 0);
        end
        else if App_MsgType(@Msg[0]) = IPC_READ_EOF then
          Break;
      end;
      Continue;
    end;
    App_WaitIPC;
  end;

  if (size = 0) or failed or gap or (nextOffset < size) or (buf = nil) then
  begin
    App_Print(W('[!] Execute failed: file not found, unreadable or too large: '));
    App_Print(name);
    App_Print(W(#10));
    if buf <> nil then App_FreeMem(QWord(buf), pages);
    Exit;
  end;

  Fs_Spawn := App_SpawnImage(name, buf, size, background) = 1;
  App_FreeMem(QWord(buf), pages);
end;

end.
