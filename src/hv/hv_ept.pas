{ hv_ept: bảng EPT (Intel) dựng từ một bể trang cho trước. Lõi thuần: không chạm phần cứng, test được trên máy chủ.
  Địa chỉ vật lý của bảng = PoolPhys + độ lệch trong bể; con trỏ ảo = PoolVirt + độ lệch. }
unit hv_ept;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
const
  EPT_R = 1; EPT_W = 2; EPT_X = 4; EPT_RWX = 7;
  EPT_MT_UC = 0; EPT_MT_WB = 6;
  EPT_OK = 0; EPT_E_POOL = -1; EPT_E_ALIGN = -2;

procedure Ept_Init(poolVirt: Pointer; poolPhys: QWord; poolPages: Cardinal);
{ Ánh xạ đồng nhất [gpa, gpa+len) với quyền perm và kiểu bộ nhớ mt; gpa/len bội của 4096. }
function  Ept_MapRange(gpa, len: QWord; perm, mt: Byte): Integer;
{ Đổi quyền của [gpa, gpa+len) (tách trang 2 MiB khi cần); perm = 0 gỡ ánh xạ. Giữ kiểu bộ nhớ cũ. }
function  Ept_SetPerm(gpa, len: QWord; perm: Byte): Integer;
{ Tra một trang: True nếu có ánh xạ; trả quyền và kiểu bộ nhớ. }
function  Ept_Query(gpa: QWord; var perm, mt: Byte): Boolean;
function  Ept_Pointer: QWord;          { giá trị nạp vào VMCS EPTP }
function  Ept_PagesUsed: Cardinal;

implementation

const
  PAGE = 4096;
  LARGE = QWord(1) shl 7;
  ADDR_MASK = QWord($000FFFFFFFFFF000);

var
  PVirt: PByte = nil;
  PPhys: QWord = 0;
  PPages: Cardinal = 0;
  PUsed: Cardinal = 0;

procedure Ept_Init(poolVirt: Pointer; poolPhys: QWord; poolPages: Cardinal);
var i: QWord; p: PByte;
begin
  PVirt := PByte(poolVirt); PPhys := poolPhys; PPages := poolPages; PUsed := 0;
  p := PVirt;
  for i := 0 to QWord(poolPages) * PAGE - 1 do p[i] := 0;
  PUsed := 1;   { trang 0 = PML4 }
end;

function Ept_PagesUsed: Cardinal; begin Result := PUsed; end;
function Ept_Pointer: QWord; begin Result := PPhys or (3 shl 3) or EPT_MT_WB; end;

function TableAt(phys: QWord): PQWord;
begin
  Result := PQWord(PVirt + (phys - PPhys));
end;

function NewTable(var phys: QWord): PQWord;
var i: Integer;
begin
  Result := nil;
  if PUsed >= PPages then Exit;
  phys := PPhys + QWord(PUsed) * PAGE;
  Result := PQWord(PVirt + QWord(PUsed) * PAGE);
  for i := 0 to 511 do Result[i] := 0;
  Inc(PUsed);
end;

{ Bảng con ở entry e (tạo nếu trống). Nếu e là trang lớn thì tách (level 2 -> bảng 4 KiB). }
function Descend(e: PQWord; level: Integer): PQWord;
var t: PQWord; ph, old: QWord; i: Integer;
begin
  Result := nil;
  if e^ = 0 then
  begin
    t := NewTable(ph);
    if t = nil then Exit;
    e^ := ph or EPT_RWX;
    Result := t; Exit;
  end;
  if (level = 2) and ((e^ and LARGE) <> 0) then
  begin
    old := e^;
    t := NewTable(ph);
    if t = nil then Exit;
    for i := 0 to 511 do t[i] := ((old and ADDR_MASK and not QWord($1FFFFF)) + QWord(i) * PAGE) or (old and QWord($FF) and not LARGE);
    e^ := ph or EPT_RWX;
    Result := t; Exit;
  end;
  Result := TableAt(e^ and ADDR_MASK);
end;

{ Entry cấp `level` (3 = PDPT, 2 = PD, 1 = PT) cho gpa; tạo bảng trung gian. }
function EntryFor(gpa: QWord; level: Integer): PQWord;
var pml4, pdpt, pd, pt: PQWord;
begin
  Result := nil;
  pml4 := TableAt(PPhys);
  pdpt := Descend(@pml4[(gpa shr 39) and 511], 4);
  if pdpt = nil then Exit;
  if level = 3 then begin Result := @pdpt[(gpa shr 30) and 511]; Exit; end;
  pd := Descend(@pdpt[(gpa shr 30) and 511], 3);
  if pd = nil then Exit;
  if level = 2 then begin Result := @pd[(gpa shr 21) and 511]; Exit; end;
  pt := Descend(@pd[(gpa shr 21) and 511], 2);
  if pt = nil then Exit;
  Result := @pt[(gpa shr 12) and 511];
end;

function Ept_MapRange(gpa, len: QWord; perm, mt: Byte): Integer;
var e: PQWord; step: QWord;
begin
  if ((gpa or len) and (PAGE - 1)) <> 0 then begin Result := EPT_E_ALIGN; Exit; end;
  while len > 0 do
  begin
    if ((gpa and $1FFFFF) = 0) and (len >= $200000) then
    begin
      e := EntryFor(gpa, 2);
      if e = nil then begin Result := EPT_E_POOL; Exit; end;
      e^ := (gpa and ADDR_MASK) or perm or (QWord(mt) shl 3) or LARGE;
      step := $200000;
    end
    else
    begin
      e := EntryFor(gpa, 1);
      if e = nil then begin Result := EPT_E_POOL; Exit; end;
      e^ := (gpa and ADDR_MASK) or perm or (QWord(mt) shl 3);
      step := PAGE;
    end;
    gpa := gpa + step; len := len - step;
  end;
  Result := EPT_OK;
end;

function Ept_SetPerm(gpa, len: QWord; perm: Byte): Integer;
var e: PQWord; pd: PQWord; mt: Byte;
begin
  if ((gpa or len) and (PAGE - 1)) <> 0 then begin Result := EPT_E_ALIGN; Exit; end;
  while len > 0 do
  begin
    pd := EntryFor(gpa, 2);
    if pd = nil then begin Result := EPT_E_POOL; Exit; end;
    if ((pd^ and LARGE) <> 0) and ((gpa and $1FFFFF) = 0) and (len >= $200000) then
    begin
      pd^ := (pd^ and not QWord(7)) or perm;       { đổi nguyên trang 2 MiB }
      gpa := gpa + $200000; len := len - $200000; Continue;
    end;
    e := EntryFor(gpa, 1);
    if e = nil then begin Result := EPT_E_POOL; Exit; end;
    if e^ <> 0 then e^ := (e^ and not QWord(7)) or perm;
    gpa := gpa + PAGE; len := len - PAGE;
  end;
  Result := EPT_OK;
end;

function Ept_Query(gpa: QWord; var perm, mt: Byte): Boolean;
var pml4, pdpt, pd, pt: PQWord; e: QWord;
begin
  Result := False; perm := 0; mt := 0;
  pml4 := TableAt(PPhys);
  e := pml4[(gpa shr 39) and 511];
  if e = 0 then Exit;
  pdpt := TableAt(e and ADDR_MASK);
  e := pdpt[(gpa shr 30) and 511];
  if e = 0 then Exit;
  pd := TableAt(e and ADDR_MASK);
  e := pd[(gpa shr 21) and 511];
  if e = 0 then Exit;
  if (e and LARGE) = 0 then
  begin
    pt := TableAt(e and ADDR_MASK);
    e := pt[(gpa shr 12) and 511];
    if e = 0 then Exit;
  end;
  perm := e and 7; mt := (e shr 3) and 7;
  Result := perm <> 0;
end;

end.
