{ hv_trace: vòng ghi vết cố định, mục 32 byte, ghi đè mục cũ nhất. Lõi thuần, test trên máy chủ.
  Mục: [0]=tsc, [1]=lõi (thấp 16 bit) | lý do (16 bit kế) << 16 | thứ tự << 32, [2]=rip, [3]=đối số. }
unit hv_trace;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
procedure Trace_Init(mem: Pointer; bytes: QWord);
procedure Trace_Add(tsc: QWord; core, reason: Word; rip, arg: QWord);
function  Trace_Count: QWord;                     { tổng đã ghi (không bị chặn bởi dung lượng) }
function  Trace_Capacity: QWord;
{ Mục thứ k tính từ mới nhất (0 = mới nhất). False nếu đã bị ghi đè hoặc chưa có. }
function  Trace_Get(k: QWord; var tsc: QWord; var core, reason: Word; var rip, arg: QWord): Boolean;
implementation
var Base: PQWord = nil; Cap: QWord = 0; Total: QWord = 0;
procedure Trace_Init(mem: Pointer; bytes: QWord);
begin Base := PQWord(mem); Cap := bytes div 32; Total := 0; end;
function Trace_Count: QWord; begin Result := Total; end;
function Trace_Capacity: QWord; begin Result := Cap; end;
procedure Trace_Add(tsc: QWord; core, reason: Word; rip, arg: QWord);
var i: QWord; e: PQWord;
begin
  if Cap = 0 then Exit;
  i := Total mod Cap;
  e := Base + i * 4;
  e[0] := tsc;
  e[1] := QWord(core) or (QWord(reason) shl 16) or (Total shl 32);
  e[2] := rip; e[3] := arg;
  Inc(Total);
end;
function Trace_Get(k: QWord; var tsc: QWord; var core, reason: Word; var rip, arg: QWord): Boolean;
var idx: QWord; e: PQWord;
begin
  Result := False;
  if (k >= Total) or (k >= Cap) then Exit;
  idx := (Total - 1 - k) mod Cap;
  e := Base + idx * 4;
  tsc := e[0]; core := Word(e[1] and $FFFF); reason := Word((e[1] shr 16) and $FFFF);
  rip := e[2]; arg := e[3];
  Result := True;
end;
end.
