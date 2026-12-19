{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: hvtest_app - what a guest sees of the hypervisor (test/automation/hv_debug_test.py).

  Prints "hvtest ready", reads one key:
    'p'  read the line-status port of COM2 (0x2F8+5). The hypervisor hides COM2 when its debug
         channel is on: the read must come back 0xFF ("hvtest: PORT HIDDEN").
    'm'  then 8 hex digits: map that physical page and read it. For hypervisor memory the read must
         fault (the hypervisor injects #GP and the kernel kills this program), so no
         "hvtest: MEM READ" line may ever appear.
  =========================================================================
}
unit hvtest_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

function HexDigit(c: Word): Integer;
begin
  HexDigit := -1;
  if (c >= Ord('0')) and (c <= Ord('9')) then HexDigit := c - Ord('0')
  else if (c >= Ord('a')) and (c <= Ord('f')) then HexDigit := c - Ord('a') + 10;
end;

function ReadKey: Word;
var c: Word;
begin
  repeat
    c := App_GetChar;
    if c = 0 then App_Yield;
  until c <> 0;
  ReadKey := c;
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  c: Word;
  i, d: Integer;
  phys, block: QWord;
  b: Byte;
  lsr: Byte;
begin
  AppApi_Init;
  App_Print(W('hvtest ready'#10));
  c := ReadKey;
  case Chr(c) of
    'p':
      begin
        App_GrantPort($2FD);
        lsr := Byte(App_InByte($2FD));
        if lsr = $FF then App_Print(W('hvtest: PORT HIDDEN'#10))
        else App_Print(W('hvtest: PORT VISIBLE'#10));
      end;
    'm':
      begin
        phys := 0;
        for i := 1 to 8 do
        begin
          d := HexDigit(ReadKey);
          if d < 0 then d := 0;
          phys := (phys shl 4) or QWord(d);
        end;
        block := App_MapPhys(phys, 1);          { 2nd argument = number of pages }
        if block = 0 then
          App_Print(W('hvtest: MEM MAPFAIL'#10))
        else
        begin
          b := PByte(block)^;
          if b = 0 then App_Print(W('hvtest: MEM READ zero'#10))
          else App_Print(W('hvtest: MEM READ nonzero'#10));
        end;
      end;
  end;
end;

end.
