unit rtc;

{ NekkoOS RTC/CMOS Reader (Pascal Port)

  Reads real-time clock values from x86 CMOS registers.
  Ported from src/RTC.cs. }

{$MODE FPC}
{$ASMMODE Intel}
{$M-}

interface

function  RTC_GetSeconds: QWord; cdecl; public name 'RTC_GetSeconds_Pas';

implementation

uses
  terminal;

{ AAL Layer 1 Port I/O primitives }
procedure Arch_WritePort8(port: Word; value: Byte); cdecl; external name 'Arch_WritePort8';
function  Arch_ReadPort8(port: Word): Byte; cdecl; external name 'Arch_ReadPort8';

function GetRTCRegister(reg: Integer): Byte; inline;
begin
  { Send address (Set bit 7 = 0x80 to disable NMI during read) }
  Arch_WritePort8($70, Byte(reg or $80));
  GetRTCRegister := Arch_ReadPort8($71);
end;

function BCDToBinary(bcd: Byte): QWord; inline;
begin
  BCDToBinary := QWord((bcd and $0F) + ((bcd div 16) * 10));
end;

function RTC_GetSeconds: QWord; cdecl;
var
  secTho, registerB: Byte;
  isBinary: Boolean;
begin
  while (GetRTCRegister($0A) and $80) <> 0 do ;

  secTho    := GetRTCRegister($00);
  registerB := GetRTCRegister($0B);
  isBinary  := (registerB and $04) <> 0;

  if isBinary then
    RTC_GetSeconds := secTho
  else
    RTC_GetSeconds := BCDToBinary(secTho);
end;

end.
