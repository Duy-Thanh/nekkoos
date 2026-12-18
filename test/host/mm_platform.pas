{ Nền tảng giả cho test host: RAM là một vùng malloc, khoá bằng CAS, "lõi" = biến theo luồng. }
unit mm_platform;
{$mode objfpc}{$H-}
interface
procedure MmPlat_HostSetup(base, bytes: QWord);   { dựng RAM giả phủ [base, base+bytes) }
procedure MmPlat_HostSetCore(c: Cardinal);
function  MmPlat_CoreId: Cardinal;
function  MmPlat_IrqSave: QWord;
procedure MmPlat_IrqRestore(state: QWord);
procedure MmPlat_Lock(var l: Cardinal);
procedure MmPlat_Unlock(var l: Cardinal);
function  MmPlat_PhysToVirt(phys: QWord): Pointer;
procedure MmPlat_Fill(p: Pointer; v: Byte; n: QWord);
function  MmPlat_AtomicAdd(var v: QWord; d: Int64): QWord;
procedure MmPlat_Log(msg: PChar);
procedure MmPlat_LogHex(v: QWord);
procedure MmPlat_Halt;
var MmHostHalted: Boolean = False;
implementation
uses SysUtils;
type EMmHalt = class(Exception);
threadvar Core: Cardinal;
var Arena: PByte = nil; ArenaBase: QWord = 0; ArenaSize: QWord = 0;
procedure MmPlat_HostSetup(base, bytes: QWord);
begin
  if Arena <> nil then FreeMem(Arena);
  GetMem(Arena, bytes); FillChar(Arena^, bytes, 0);
  ArenaBase := base; ArenaSize := bytes;
end;
procedure MmPlat_HostSetCore(c: Cardinal); begin Core := c; end;
function MmPlat_CoreId: Cardinal; begin Result := Core; end;
function MmPlat_IrqSave: QWord; begin Result := 0; end;
procedure MmPlat_IrqRestore(state: QWord); begin end;
procedure MmPlat_Lock(var l: Cardinal);
begin
  while InterlockedCompareExchange(l, 1, 0) <> 0 do ;
end;
procedure MmPlat_Unlock(var l: Cardinal);
begin InterlockedExchange(l, 0); end;
function MmPlat_PhysToVirt(phys: QWord): Pointer;
begin
  if (phys < ArenaBase) or (phys >= ArenaBase + ArenaSize) then begin Result := nil; Exit; end;
  Result := Arena + (phys - ArenaBase);
end;
procedure MmPlat_Fill(p: Pointer; v: Byte; n: QWord); begin FillChar(p^, n, v); end;
function MmPlat_AtomicAdd(var v: QWord; d: Int64): QWord;
begin Result := QWord(InterlockedExchangeAdd64(Int64(v), d)); end;
procedure MmPlat_Log(msg: PChar); begin Write(msg); end;
procedure MmPlat_LogHex(v: QWord); begin Write(IntToHex(v, 1)); end;
procedure MmPlat_Halt; begin MmHostHalted := True; raise EMmHalt.Create('mm panic'); end;
end.
