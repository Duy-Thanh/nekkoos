program hv_ept_test;
{$mode objfpc}{$H-}
uses SysUtils, hv_ept;
var fails: Integer = 0; pool: PByte;
procedure Check(c: Boolean; const m: string); begin if not c then begin Inc(fails); WriteLn('FAIL: ', m); end; end;
var p, mt: Byte;
begin
  GetMem(pool, 64 * 4096);
  Ept_Init(pool, QWord($70000000), 64);
  Check(Ept_MapRange(0, QWord(1024) * 1024 * 1024, EPT_RWX, EPT_MT_WB) = EPT_OK, 'map 1GiB');
  Check(Ept_PagesUsed <= 4, 'few tables for 1GiB with 2MiB pages: ' + IntToStr(Ept_PagesUsed));
  Check(Ept_Query($12345000, p, mt) and (p = 7) and (mt = EPT_MT_WB), 'query mapped');
  Check(not Ept_Query(QWord(2) * 1024 * 1024 * 1024, p, mt), 'unmapped beyond');
  { gỡ ánh xạ một trang giữa trang 2 MiB: phải tách }
  Check(Ept_SetPerm($200000 + 5 * 4096, 4096, 0) = EPT_OK, 'unmap one page');
  Check(not Ept_Query($200000 + 5 * 4096, p, mt), 'that page gone');
  Check(Ept_Query($200000 + 4 * 4096, p, mt) and (p = 7), 'neighbour kept');
  Check(Ept_Query($200000 + 6 * 4096, p, mt) and (p = 7), 'neighbour 2 kept');
  Check(Ept_Query($400000, p, mt) and (p = 7), 'next 2MiB intact');
  { chỉ-đọc }
  Check(Ept_SetPerm($600000 + 4096, 4096, EPT_R or EPT_X) = EPT_OK, 'write-protect');
  Check(Ept_Query($600000 + 4096, p, mt) and (p = 5) and (mt = EPT_MT_WB), 'perm 5, mt kept');
  { UC cho MMIO, trang lẻ }
  Check(Ept_MapRange($FEE00000, 4096, EPT_RWX, EPT_MT_UC) = EPT_OK, 'map apic page');
  Check(Ept_Query($FEE00000, p, mt) and (mt = EPT_MT_UC), 'apic UC');
  Check(Ept_MapRange(1, 4096, 7, 6) = EPT_E_ALIGN, 'align error');
  Check((Ept_Pointer and $FFF) = (3 shl 3 or 6), 'eptp flags');
  { cạn bể }
  Ept_Init(pool, QWord($70000000), 2);
  Check(Ept_MapRange($1000, 4096, 7, 6) = EPT_E_POOL, 'pool exhausted reported');
  if fails = 0 then WriteLn('EPT ALL PASS') else Halt(1);
end.
