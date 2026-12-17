{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: isotest_app - negative tests for process isolation (x86_64).

  Prints "isotest ready", reads one key and attempts one forbidden thing.
  Every line containing "BAD" means the kernel let it happen. See
  test/automation/isolation_test.py.
  =========================================================================
}
unit isotest_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}
{$ASMMODE Intel}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

var
  { A lone RET in the data segment: executing it must fault. }
  DataCode: array[0..15] of Byte = ($C3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);

{ IN from the IDE status port, which only the disk daemon was granted. }
procedure ReadForeignPort; assembler; nostackframe;
asm
  mov dx, $1F7
  in al, dx
end;

procedure AppMain; cdecl; public name 'AppMain';
type
  TProc = procedure;
var
  c: Word;
  block: QWord;
  p: PByte;
  run: TProc;
  info: PPointer;
  b: Byte;
  pid: LongInt;
  answer: QWord;
  i: Integer;
  digit: array[0..1] of Word;
begin
  AppApi_Init;
  App_Print(W('isotest ready'#10));
  repeat
    c := App_GetChar;
    if (c < Ord('a')) or (c > Ord('z')) then
    begin
      c := 0;
      App_Yield;
    end;
  until c <> 0;

  case Chr(c) of
    'i':
      begin
        ReadForeignPort;
        App_Print(W('isotest: BAD foreign I/O port readable'#10));
      end;
    'w':
      begin
        p := PByte(@AppMain);
        p^ := p^;
        App_Print(W('isotest: BAD code is writable'#10));
      end;
    'x':
      begin
        run := TProc(@DataCode[0]);
        run();
        App_Print(W('isotest: BAD data is executable'#10));
      end;
    'g':
      begin
        { MapPhys is followed by a guard page. }
        block := App_MapPhys($100000, 1);
        b := PByte(block + 4096)^;
        if b = 0 then App_Print(W('isotest: BAD guard page readable'#10))
        else App_Print(W('isotest: BAD guard page readable.'#10));
      end;
    'c':
      begin
        { Running as root is not enough: without the capability the call is
          refused. The thread sheds its rights first, then asks for MMIO. }
        App_DropCaps(0);
        App_Print(W('isotest: capability dropped'#10));
        if App_MapPhys($100000, 1) <> 0 then
          App_Print(W('isotest: BAD mapped MMIO without the capability'#10));
      end;
    'r':
      begin
        { Synchronous IPC against rpctest.exe (started as a daemon). }
        pid := App_GetPIDByName(W('rpctest.exe'));
        if pid < 0 then
          App_Print(W('isotest: BAD no rpctest server'#10))
        else
        begin
          if (App_Call(QWord(pid), $7001, 20, @answer) = 1) and (answer = 41) then
            App_Print(W('isotest: OK call answered'#10))
          else
            App_Print(W('isotest: BAD call not answered'#10));
          { Only the thread that was called may answer: a reply to a thread
            that is not waiting on us is refused. }
          if App_Reply(QWord(pid), 1) = 0 then
            App_Print(W('isotest: OK forged reply refused'#10))
          else
            App_Print(W('isotest: BAD forged reply accepted'#10));
          { The server swallows payload 999: the call must time out. }
          if App_Call(QWord(pid), $7001, 999, @answer) = 0 then
            App_Print(W('isotest: OK call timed out'#10))
          else
            App_Print(W('isotest: BAD unanswered call returned'#10));
        end;
      end;
    'd':
      begin
        { The window shared by the disk daemons maps raw sector data. A
          program without the disk rights must not get it, root or not. }
        App_DropCaps(0);
        if App_GetSharedMem = 0 then
          App_Print(W('isotest: OK disk window refused'#10))
        else
          App_Print(W('isotest: BAD got the disk window'#10));
      end;
    's':
      begin
        { A process serial is never reused; the thread slot may be. }
        pid := App_GetPIDByName(W('isotest.exe'));
        if pid < 0 then
          App_Print(W('isotest: BAD no own slot'#10))
        else
        begin
          answer := App_ThreadSerial(Cardinal(pid));
          App_Print(W('isotest: serial='));
          for i := 15 downto 0 do
          begin
            digit[0] := Word(Ord('0') + ((answer shr (i * 4)) and 15));
            if digit[0] > Ord('9') then digit[0] := digit[0] + 7;
            App_Print(@digit[0]);
          end;
          App_Print(W(#10));
          if App_ThreadSerial(60000) <> 0 then
            App_Print(W('isotest: BAD serial for a slot that does not exist'#10));
        end;
      end;
    'p':
      begin
        { The 55-byte record starts 8 bytes before the end of the block. }
        block := App_AllocMem(1);
        info := PPointer(block + 4096 - 8);
        if App_GetProcessInfo(0, PPointer(@info)^) = 0 then
          App_Print(W('isotest: OK range refused'#10))
        else
          App_Print(W('isotest: BAD record written past the block'#10));
      end;
  end;
  App_Exit;
end;

end.
