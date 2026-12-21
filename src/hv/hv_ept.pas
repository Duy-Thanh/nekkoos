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
  EPT_OK = 0; EPT_E_POOL = -1; EPT_E_ALIGN = -2; EPT_E_ARG = -3;   { EPT_E_ARG: perm/mt ngoài miền, dải quấn vòng hoặc vượt 2^48 }

procedure Ept_Init(poolVirt: Pointer; poolPhys: QWord; poolPages: Cardinal);
{ Ánh xạ đồng nhất [gpa, gpa+len) với quyền perm và kiểu bộ nhớ mt; gpa/len bội của 4096. }
function  Ept_MapRange(gpa, len: QWord; perm, mt: Byte): Integer;
{ Đổi quyền của [gpa, gpa+len) (tách trang 2 MiB khi cần); perm = 0 gỡ ánh xạ. Giữ kiểu bộ nhớ cũ. }
function  Ept_SetPerm(gpa, len: QWord; perm: Byte): Integer;
{ Tra một trang: True nếu có ánh xạ; trả quyền và kiểu bộ nhớ. }
{ Như Ept_SetPerm nhưng quyền mới = quyền cũ AND mask: KHÔNG BAO GIỜ nới quyền. Dùng cho mọi thao tác "thu hẹp"
  (theo dõi ghi...), để một địa chỉ sai không thể mở lại vùng đã ẩn (perm 0). }
function  Ept_RestrictPerm(gpa, len: QWord; mask: Byte): Integer;
function  Ept_Query(gpa: QWord; var perm, mt: Byte): Boolean;
function  Ept_Pointer: QWord;          { giá trị nạp vào VMCS EPTP }
function  Ept_PagesUsed: Cardinal;

implementation

const
  PAGE = 4096;
  LARGE = QWord(1) shl 7;
  PRES = QWord(1) shl 52;                { bit phần mềm (bị phần cứng bỏ qua): trang đã được ánh xạ, kể cả khi quyền = 0 }
  GPA_LIMIT = QWord(1) shl 48;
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
    for i := 0 to 511 do t[i] := ((old and ADDR_MASK and not QWord($1FFFFF)) + QWord(i) * PAGE) or (old and (QWord($FF) or PRES) and not LARGE);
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

procedure SetPtRange(pt: PQWord; gpa, bytes: QWord; perm: Byte; restrict: Boolean);
var i: QWord; k: QWord;
begin
  for i := 0 to bytes div PAGE - 1 do
  begin
    k := ((gpa shr 12) + i) and 511;
    if pt[k] <> 0 then
    begin
      if restrict then pt[k] := (pt[k] and not QWord(7)) or ((pt[k] and 7) and perm)
      else pt[k] := (pt[k] and not QWord(7)) or perm;
    end;
  end;
end;

function ArgsOk(gpa, len: QWord): Boolean;
begin
  Result := (gpa < GPA_LIMIT) and (len <= GPA_LIMIT - gpa);   { không quấn vòng, trong 48 bit }
end;

function Ept_MapRange(gpa, len: QWord; perm, mt: Byte): Integer;
var e, pd: PQWord; step: QWord;
begin
  if ((gpa or len) and (PAGE - 1)) <> 0 then begin Result := EPT_E_ALIGN; Exit; end;
  if (perm > EPT_RWX) or not (mt in [0, 1, 4, 5, 6]) or not ArgsOk(gpa, len) then begin Result := EPT_E_ARG; Exit; end;
  while len > 0 do
  begin
    pd := nil;
    if ((gpa and $1FFFFF) = 0) and (len >= $200000) then
    begin
      pd := EntryFor(gpa, 2);
      if pd = nil then begin Result := EPT_E_POOL; Exit; end;
    end;
    { Trang lớn chỉ khi entry PD đang trống hoặc đã là trang lớn: nếu đang trỏ một bảng PT thì ghi đè sẽ bỏ rơi bảng đó (bể bump không thu hồi). }
    if (pd <> nil) and ((pd^ = 0) or ((pd^ and LARGE) <> 0)) then
    begin
      pd^ := (gpa and ADDR_MASK) or perm or (QWord(mt) shl 3) or LARGE or PRES;
      step := $200000;
    end
    else
    begin
      e := EntryFor(gpa, 1);
      if e = nil then begin Result := EPT_E_POOL; Exit; end;
      e^ := (gpa and ADDR_MASK) or perm or (QWord(mt) shl 3) or PRES;
      step := PAGE;
    end;
    gpa := gpa + step; len := len - step;
  end;
  Result := EPT_OK;
end;

{ Entry PD của gpa, KHÔNG tạo bảng: nil nếu PML4/PDPT chưa có. }
function PeekPd(gpa: QWord): PQWord;
var e: QWord; t: PQWord;
begin
  Result := nil;
  e := TableAt(PPhys)[(gpa shr 39) and 511]; if e = 0 then Exit;
  t := TableAt(e and ADDR_MASK);
  e := t[(gpa shr 30) and 511]; if e = 0 then Exit;
  t := TableAt(e and ADDR_MASK);
  Result := @t[(gpa shr 21) and 511];
end;

function ChangePerm(gpa, len: QWord; perm: Byte; restrict: Boolean): Integer;
var pd, pt: PQWord; chunk: QWord;
begin
  if ((gpa or len) and (PAGE - 1)) <> 0 then begin Result := EPT_E_ALIGN; Exit; end;
  if (perm > EPT_RWX) or not ArgsOk(gpa, len) then begin Result := EPT_E_ARG; Exit; end;
  while len > 0 do
  begin
    chunk := $200000 - (gpa and $1FFFFF);          { phần còn lại của trang 2 MiB chứa gpa }
    if chunk > len then chunk := len;
    pd := PeekPd(gpa);
    if (pd <> nil) and (pd^ <> 0) then             { vùng chưa ánh xạ: không có gì để đổi, và không cấp bảng }
    begin
      if ((pd^ and LARGE) <> 0) and (chunk = $200000) then
        if restrict then pd^ := (pd^ and not QWord(7)) or ((pd^ and 7) and perm)
        else pd^ := (pd^ and not QWord(7)) or perm      { đổi nguyên trang 2 MiB }
      else
      begin
        if (pd^ and LARGE) <> 0 then               { chỉ một phần: tách (đây là chỗ duy nhất cần cấp bảng) }
        begin
          pt := EntryFor(gpa, 1);
          if pt = nil then begin Result := EPT_E_POOL; Exit; end;
          pd := PeekPd(gpa);
        end;
        pt := TableAt(pd^ and ADDR_MASK);
        SetPtRange(pt, gpa, chunk, perm, restrict);
      end;
    end;
    gpa := gpa + chunk; len := len - chunk;
  end;
  Result := EPT_OK;
end;

function Ept_SetPerm(gpa, len: QWord; perm: Byte): Integer;
begin Result := ChangePerm(gpa, len, perm, False); end;

function Ept_RestrictPerm(gpa, len: QWord; mask: Byte): Integer;
begin Result := ChangePerm(gpa, len, mask, True); end;

function Ept_Query(gpa: QWord; var perm, mt: Byte): Boolean;
var pml4, pdpt, pd, pt: PQWord; e: QWord;
begin
  Result := False; perm := 0; mt := 0;
  if gpa >= GPA_LIMIT then Exit;          { chỉ số PML4 chỉ lấy 9 bit: không chặn thì 2^48+x bị gấp về x }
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
