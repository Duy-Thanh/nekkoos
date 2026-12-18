{ mm_platform (ARM64, UART PL011 ở 0x09000000): nối mm_frame với phần cứng. Không dùng apic/pmm để khỏi vòng phụ thuộc:
  số lõi do kernel cấp qua MmPlat_SetCoreIdProvider sau khi APIC chạy (trước đó mọi nơi gọi là lõi 0). }
unit mm_platform;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
procedure MmPlat_SetCoreIdProvider(fn: Pointer);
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
implementation
uses arch_interface, libc;
type TMmCoreIdFn = function: Cardinal;
var Provider: TMmCoreIdFn = nil;
procedure MmPlat_SetCoreIdProvider(fn: Pointer); begin Provider := TMmCoreIdFn(fn); end;
function MmPlat_CoreId: Cardinal;
begin
  if Provider = nil then Result := 0 else Result := Provider();
end;
function MmPlat_IrqSave: QWord;
begin
  Result := Arch_InterruptsEnabled;
  Arch_DisableInterrupts;
end;
procedure MmPlat_IrqRestore(state: QWord);
begin
  if state <> 0 then Arch_EnableInterrupts;
end;
procedure MmPlat_Lock(var l: Cardinal); begin Arch_SpinlockAcquire(@l); end;
procedure MmPlat_Unlock(var l: Cardinal); begin Arch_SpinlockRelease(@l); end;
function MmPlat_PhysToVirt(phys: QWord): Pointer; begin Result := Pointer(phys); end;
procedure MmPlat_Fill(p: Pointer; v: Byte; n: QWord);
var chunk: Cardinal;
begin
  while n > 0 do
  begin
    if n > $40000000 then chunk := $40000000 else chunk := Cardinal(n);
    MemSet(p, v, chunk);
    p := Pointer(PtrUInt(p) + chunk);
    n := n - chunk;
  end;
end;
function MmPlat_AtomicAdd(var v: QWord; d: Int64): QWord;
begin Result := Arch_AtomicAdd64(v, QWord(d)); end;
procedure Out(c: Byte);
begin
  if c = 10 then Arch_WriteMmio32(QWord($09000000), 13);
  Arch_WriteMmio32(QWord($09000000), c);
end;
procedure MmPlat_Log(msg: PChar);
begin
  while msg^ <> #0 do begin Out(Ord(msg^)); Inc(msg); end;
end;
procedure MmPlat_LogHex(v: QWord);
var i: Integer; d: Byte;
begin
  Out(Ord('$'));
  for i := 15 downto 0 do
  begin
    d := (v shr (i * 4)) and $F;
    if d < 10 then Out(48 + d) else Out(55 + d);
  end;
end;
procedure MmPlat_Halt;
begin
  Arch_DisableInterrupts;
  while True do Arch_Halt;
end;
end.
