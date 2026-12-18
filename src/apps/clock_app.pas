{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: clock_app - the CMOS clock server (x86_64).

  Owns ports 0x70/0x71. A client asks with a synchronous call (CLOCK_PRINT);
  the server prints the date and time on the console and replies 1.
  =========================================================================
}
unit clock_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

const
  CLOCK_PRINT = $B301;
  CMOS_INDEX  = $70;
  CMOS_DATA   = $71;

  { The CMOS keeps UTC; this is the zone the machine is shown in. }
  ZONE_HOURS  = 7;

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

function ReadReg(reg: Word): Byte;
begin
  { Bit 7 of the index port disables NMI while the register is read. }
  App_OutByte(CMOS_INDEX, reg or $80);
  ReadReg := Byte(App_InByte(CMOS_DATA));
end;

function FromBcd(v: Byte): QWord;
begin
  FromBcd := QWord((v and $0F) + (v shr 4) * 10);
end;

procedure PrintDec2(v: QWord);
var buf: array[0..2] of Word;
begin
  buf[0] := Word(Ord('0') + (v div 10) mod 10);
  buf[1] := Word(Ord('0') + v mod 10);
  buf[2] := 0;
  App_Print(@buf[0]);
end;

procedure PrintDec4(v: QWord);
begin
  PrintDec2(v div 100);
  PrintDec2(v mod 100);
end;

procedure PrintTime;
var
  rawSec, rawMin, rawHour, rawDay, rawMonth, rawYear, regB: Byte;
  sec, min, hour, day, month, year: QWord;
begin
  { Wait for an update in progress to finish. }
  while (ReadReg($0A) and $80) <> 0 do App_Yield;

  rawSec := ReadReg($00);  rawMin := ReadReg($02);  rawHour := ReadReg($04);
  rawDay := ReadReg($07);  rawMonth := ReadReg($08); rawYear := ReadReg($09);
  regB := ReadReg($0B);

  if (regB and $04) <> 0 then
  begin
    sec := rawSec; min := rawMin; hour := rawHour;
    day := rawDay; month := rawMonth; year := rawYear;
  end
  else
  begin
    sec := FromBcd(rawSec); min := FromBcd(rawMin); hour := FromBcd(rawHour and $7F);
    day := FromBcd(rawDay); month := FromBcd(rawMonth); year := FromBcd(rawYear);
  end;

  { 12-hour clock with the PM bit set. }
  if ((regB and $02) = 0) and ((rawHour and $80) <> 0) then hour := (hour + 12) mod 24;

  year := year + 2000;
  hour := (hour + ZONE_HOURS) mod 24;

  App_Print(W('[*] Hardware CMOS Time: '));
  PrintDec2(day);   App_Print(W('/'));
  PrintDec2(month); App_Print(W('/'));
  PrintDec4(year);  App_Print(W('  '));
  PrintDec2(hour);  App_Print(W(':'));
  PrintDec2(min);   App_Print(W(':'));
  PrintDec2(sec);   App_Print(W(#10));
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
begin
  AppApi_Init;
  App_GrantPort(CMOS_INDEX);
  App_GrantPort(CMOS_DATA);
  while True do
  begin
    if App_ReceiveIPC(@m) = 1 then
    begin
      if m.MsgType = $DEAD then App_Exit
      else if m.MsgType = CLOCK_PRINT then
      begin
        PrintTime;
        App_Reply(m.Sender, 1);
      end;
    end
    else
      App_WaitIPC;
  end;
end;

end.
