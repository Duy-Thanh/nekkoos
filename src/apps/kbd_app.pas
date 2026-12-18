{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: kbd_app - the keyboard server.

  The kernel's IRQ 1 handler reads the scancode (the controller keeps the
  interrupt asserted until it is read) and sends it here, stamped with the
  interrupt sender id that no program can use. This server turns scancodes
  into characters (scancode.pas), queues them, and hands them out:

    KBD_GETCHAR (call): reply = the next character, or 0 when there is none
    or when the caller is not the foreground program.

  Only the foreground program may read keys, so a background program cannot
  watch what is typed into another.
  =========================================================================
}
unit kbd_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, scancode;

const
  KBD_GETCHAR         = $B201;
  IRQ_SENDER_KEYBOARD = $FFFF0001;
  IPC_SCANCODE        = 1;
  NO_FOREGROUND       = $FFFFFFFF;
  QUEUE_SIZE          = 256;

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

var
  Queue: array[0..QUEUE_SIZE - 1] of Word;
  Head, Tail: Integer;

procedure Push(c: Word);
var next: Integer;
begin
  next := (Head + 1) mod QUEUE_SIZE;
  if next <> Tail then
  begin
    Queue[Head] := c;
    Head := next;
  end;                       { full: the oldest keys are kept, new ones dropped }
end;

function Pop: Word;
begin
  if Head = Tail then Pop := 0
  else
  begin
    Pop := Queue[Tail];
    Tail := (Tail + 1) mod QUEUE_SIZE;
  end;
end;

{ A program may read keys when it is the foreground one, or when nobody is. }
function MayRead(client: Cardinal): Boolean;
var fg: QWord;
begin
  fg := App_GetForeground;
  MayRead := (fg = NO_FOREGROUND) or (fg = client);
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
  c: Word;
begin
  AppApi_Init;
  Head := 0;
  Tail := 0;
  while True do
  begin
    if App_ReceiveIPC(@m) = 1 then
    begin
      if (m.MsgType = IPC_SCANCODE) and (m.Sender = IRQ_SENDER_KEYBOARD) then
      begin
        c := Kbd_ProcessScanCode(Byte(m.Payload));
        if c <> 0 then Push(c);
      end
      else if m.MsgType = KBD_GETCHAR then
      begin
        if MayRead(m.Sender) then App_Reply(m.Sender, Pop)
        else App_Reply(m.Sender, 0);
      end;
    end
    else
      App_WaitIPC;
  end;
end;

end.
