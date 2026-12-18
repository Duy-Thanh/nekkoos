{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: pci_app - PCI configuration-space server (x86_64).

  Owns ports 0xCF8-0xCFF. A client asks with a synchronous call
  (type PCI_SCAN); the server lists every device that answers, on the
  console, then replies 1. The kernel keeps no PCI code beyond the boot-time
  step that switches DMA off (pci.pas).
  =========================================================================
}
unit pci_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

const
  PCI_SCAN       = $B001;
  CONFIG_ADDRESS = $CF8;
  CONFIG_DATA    = $CFC;
  ENABLE_BIT     = $80000000;

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

function ConfigRead(bus, slot, offset: Cardinal): Cardinal;
begin
  App_OutDword(CONFIG_ADDRESS, (bus shl 16) or (slot shl 11) or (offset and $FC) or ENABLE_BIT);
  ConfigRead := App_InDword(CONFIG_DATA);
end;

{ 0x + 16 hex digits, like the shell's numbers. }
procedure PrintHex(v: QWord);
var
  buf: array[0..18] of Word;
  i: Integer;
  d: Word;
begin
  buf[0] := Ord('0');
  buf[1] := Ord('x');
  for i := 0 to 15 do
  begin
    d := Word((v shr ((15 - i) * 4)) and $F);
    if d < 10 then buf[2 + i] := 48 + d else buf[2 + i] := 55 + d;
  end;
  buf[18] := 0;
  App_Print(@buf[0]);
end;

procedure Scan;
var
  bus, slot: Cardinal;
  reg0, reg8: Cardinal;
  count: QWord;
begin
  App_Print(W('[*] Scanning PCI Bus for attached hardware...'#13#10));
  count := 0;
  for bus := 0 to 255 do
    for slot := 0 to 31 do
    begin
      reg0 := ConfigRead(bus, slot, 0);
      if (reg0 and $FFFF = $FFFF) or (reg0 and $FFFF = 0) then Continue;
      if (reg0 shr 16 = 0) or (reg0 shr 16 = $FFFF) then Continue;
      reg8 := ConfigRead(bus, slot, 8);
      if reg8 shr 24 = 0 then Continue;
      App_Print(W('B:'));
      PrintHex(bus);
      App_Print(W(' S:'));
      PrintHex(slot);
      App_Print(W(' | Ven: '));
      PrintHex(reg0 and $FFFF);
      App_Print(W(' Dev: '));
      PrintHex(reg0 shr 16);
      App_Print(W(' | Class: '));
      PrintHex(reg8 shr 24);
      App_Print(W(#13#10));
      Inc(count);
    end;
  App_Print(W('[+] Total PCI devices found: '));
  PrintHex(count);
  App_Print(W(#13#10));
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
  p: Word;
begin
  AppApi_Init;
  for p := CONFIG_ADDRESS to CONFIG_DATA + 3 do App_GrantPort(p);
  while True do
  begin
    if App_ReceiveIPC(@m) = 1 then
    begin
      if m.MsgType = $DEAD then App_Exit
      else if m.MsgType = PCI_SCAN then
      begin
        Scan;
        App_Reply(m.Sender, 1);
      end;
    end
    else
      App_WaitIPC;
  end;
end;

end.
