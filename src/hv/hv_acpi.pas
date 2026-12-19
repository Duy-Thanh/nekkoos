{ hv_acpi: lấy danh sách APIC ID của các CPU đang bật từ bảng MADT. Lõi thuần (chỉ đọc bộ nhớ qua con trỏ), test trên máy chủ. }
unit hv_acpi;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
{ Ghi tối đa maxIds APIC ID (xAPIC, <= 254) vào ids; trả số CPU đã ghi. `skipped` = số CPU bỏ qua (x2APIC id lớn hoặc quá chỗ). }
function Acpi_CpuApicIds(rsdp: QWord; ids: PByte; maxIds: Cardinal; var skipped: Cardinal): Cardinal;
implementation

function Sig(p: PByte; a, b, c, d: Char): Boolean;
begin
  Result := (p[0] = Ord(a)) and (p[1] = Ord(b)) and (p[2] = Ord(c)) and (p[3] = Ord(d));
end;

function Acpi_CpuApicIds(rsdp: QWord; ids: PByte; maxIds: Cardinal; var skipped: Cardinal): Cardinal;
var
  r, t, madt, e, entry: PByte;
  rev: Byte;
  n, i, len, mlen: Cardinal;
  stride: Cardinal;
  tableAddr: QWord;
  p: PByte;
  typ, elen: Byte;
  flags: Cardinal;
begin
  Result := 0; skipped := 0;
  if rsdp = 0 then Exit;
  r := PByte(rsdp);
  if not ((r[0] = Ord('R')) and (r[1] = Ord('S')) and (r[2] = Ord('D')) and (r[3] = Ord(' '))) then Exit;
  rev := r[15];
  if (rev >= 2) and (PQWord(r + 24)^ <> 0) then begin t := PByte(PQWord(r + 24)^); stride := 8; end
  else begin t := PByte(QWord(PCardinal(r + 16)^)); stride := 4; end;
  if t = nil then Exit;
  len := PCardinal(t + 4)^;
  if len < 36 then Exit;
  n := (len - 36) div stride;
  madt := nil;
  for i := 0 to n - 1 do
  begin
    if stride = 8 then tableAddr := PQWord(t + 36 + i * 8)^ else tableAddr := PCardinal(t + 36 + i * 4)^;
    if tableAddr = 0 then Continue;
    if Sig(PByte(tableAddr), 'A', 'P', 'I', 'C') then begin madt := PByte(tableAddr); Break; end;
  end;
  if madt = nil then Exit;
  mlen := PCardinal(madt + 4)^;
  p := madt + 44;
  e := madt + mlen;
  while p + 2 <= e do
  begin
    typ := p[0]; elen := p[1];
    if elen < 2 then Break;
    if (typ = 0) and (elen >= 8) then
    begin
      flags := PCardinal(p + 4)^;
      if (flags and 3) <> 0 then          { bit0 enabled, bit1 online-capable }
      begin
        if (p[3] > 254) or (Result >= maxIds) then Inc(skipped)
        else begin ids[Result] := p[3]; Inc(Result); end;
      end;
    end
    else if (typ = 9) and (elen >= 16) then
    begin
      if (PCardinal(p + 8)^ and 3) <> 0 then
      begin
        { x2APIC entry: dùng được nếu id còn vừa xAPIC và chưa có trong danh sách (BIOS hay lặp cả hai loại) }
        if (PCardinal(p + 4)^ <= 254) and (Result < maxIds) then
        begin
          flags := 0;
          for i := 0 to Result - 1 do if ids[i] = Byte(PCardinal(p + 4)^) then flags := 1;
          if flags = 0 then begin ids[Result] := Byte(PCardinal(p + 4)^); Inc(Result); end;
        end
        else Inc(skipped);
      end;
    end;
    p := p + elen;
  end;
end;
end.
