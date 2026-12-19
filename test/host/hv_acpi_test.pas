program hv_acpi_test;
{$mode objfpc}{$H-}
uses SysUtils, hv_acpi;
var buf: PByte; fails: Integer = 0;
procedure Check(c: Boolean; const m: string); begin if not c then begin Inc(fails); WriteLn('FAIL: ', m); end; end;
var ids: array[0..15] of Byte; sk, n: Cardinal; rsdp, xsdt, madt: PByte; p: PByte;
procedure Hdr(t: PByte; sig: string; len: Cardinal);
begin FillChar(t^, len, 0); Move(sig[1], t^, 4); PCardinal(t + 4)^ := len; end;
begin
  GetMem(buf, 4096); FillChar(buf^, 4096, 0);
  rsdp := buf; xsdt := buf + 256; madt := buf + 512;
  Move('RSD PTR ', rsdp^, 8); rsdp[15] := 2; PQWord(rsdp + 24)^ := QWord(xsdt);
  Hdr(xsdt, 'XSDT', 36 + 8); PQWord(xsdt + 36)^ := QWord(madt);
  Hdr(madt, 'APIC', 44 + 8 * 3 + 16);
  p := madt + 44;
  p[0] := 0; p[1] := 8; p[2] := 0; p[3] := 0; PCardinal(p + 4)^ := 1;      { cpu 0 bật }
  p := p + 8; p[0] := 0; p[1] := 8; p[2] := 1; p[3] := 2; PCardinal(p + 4)^ := 1;   { cpu apic 2 bật }
  p := p + 8; p[0] := 0; p[1] := 8; p[2] := 2; p[3] := 4; PCardinal(p + 4)^ := 0;   { tắt: bỏ }
  p := p + 8; p[0] := 9; p[1] := 16; PCardinal(p + 4)^ := 300; PCardinal(p + 8)^ := 1;  { x2apic id 300: bỏ qua }
  n := Acpi_CpuApicIds(QWord(rsdp), @ids, 16, sk);
  Check(n = 2, 'two enabled cpus, got ' + IntToStr(n));
  Check((ids[0] = 0) and (ids[1] = 2), 'ids');
  Check(sk = 1, 'one skipped (x2apic 300), got ' + IntToStr(sk));
  n := Acpi_CpuApicIds(QWord(rsdp), @ids, 1, sk);
  Check((n = 1) and (sk = 2), 'maxIds respected');
  rsdp[0] := Ord('X');
  Check(Acpi_CpuApicIds(QWord(rsdp), @ids, 16, sk) = 0, 'bad signature');
  if fails = 0 then WriteLn('ACPI ALL PASS') else Halt(1);
end.
