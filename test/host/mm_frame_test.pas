program mm_frame_test;
{$mode objfpc}{$H-}
uses cthreads, SysUtils, Classes, mm_platform, mm_frame;
const BASE = QWord($40000000); BYTES = QWord(64) * 1024 * 1024;   { 64 MiB tại 1 GiB: RAM không bắt đầu từ 0 }
var fails: Integer = 0;
procedure Check(c: Boolean; const m: string);
begin if not c then begin Inc(fails); WriteLn('FAIL: ', m); end; end;
procedure Setup;
var reg: array[0..8] of QWord; pin: array[0..1] of QWord;
begin
  MmPlat_HostSetup(BASE, BYTES);
  reg[0] := BASE; reg[1] := BYTES div 4096; reg[2] := MMR_USABLE;
  { một vùng RESERVED chồng lên giữa, và một lỗ hổng }
  reg[3] := BASE + 8*1024*1024; reg[4] := 256; reg[5] := MMR_RESERVED;
  pin[0] := BASE div 4096 + 4000; pin[1] := 2;
  MmFrame_Init(@reg, 2, @pin, 1);
  MmFrame_SetStrict(False);
end;
var held: array[0..40000] of QWord; nheld: Integer;

procedure TestBasic;
var a, b, tot0, f0: QWord; r: Cardinal; k: Byte; o: Cardinal; i: Integer;
begin
  Setup;
  Check(MmFrame_CheckInvariants = 0, 'init invariants');
  f0 := MmFrame_FreeCount; tot0 := MmFrame_TotalCount;
  Check(f0 = tot0, 'free=total at start');
  a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 3);
  Check(a <> 0, 'alloc 1');
  Check(MmFrame_Info(a, r, k, o) = MM_OK, 'info');
  Check((r = 1) and (k = MMK_KERNEL) and (o = 3), 'info fields');
  Check(MmFrame_OwnedCount(3) = 1, 'owned 1');
  Check(MmFrame_Ref(a) = MM_OK, 'ref');
  Check(MmFrame_Free(a) = MM_OK, 'free (ref 2->1)');
  Check(MmFrame_OwnedCount(3) = 1, 'still owned');
  Check(MmFrame_Free(a) = MM_OK, 'free last');
  Check(MmFrame_OwnedCount(3) = 0, 'owned 0');
  Check(MmFrame_Free(a) = MM_E_NOTUSED, 'double free');
  Check(MmFrame_Ref(a) = MM_E_NOTUSED, 'ref freed');
  Check(MmFrame_Free(a + 1) = MM_E_BADADDR, 'unaligned');
  Check(MmFrame_Free(0) = MM_E_BADADDR, 'outside RAM');
  Check(MmFrame_Free(BASE) = MM_E_RESERVED, 'metadata frame reserved');
  Check(MmFrame_Free(BASE + 8*1024*1024) = MM_E_RESERVED, 'reserved region');
  Check(MmFrame_Free(BASE + 4000*4096) = MM_E_RESERVED, 'pinned');
  Check(MmFrame_CheckInvariants = 0, 'invariants after errors');
  { multi-page, không luỹ thừa 2: phần dư phải trả về }
  b := MmFrame_Alloc(5, 0, MMK_USER_DATA, 4);
  Check(b <> 0, 'alloc 5');
  Check(MmFrame_OwnedCount(4) = 5, 'owned 5');
  Check(MmFrame_CheckInvariants = 0, 'inv after alloc 5');
  for i := 0 to 4 do Check(MmFrame_Free(b + QWord(i) * 4096) = MM_OK, 'free run');
  Check(MmFrame_FreeCount = f0, 'free count restored');
  Check(MmFrame_CheckInvariants = 0, 'inv after free run');
  Check(MmFrame_Alloc(1 shl 19, 0, 1, 0) = 0, 'alloc too big');
end;

var hAddr: array[0..40000] of QWord; hSize: array[0..40000] of Cardinal;

procedure FreeBlock(a: QWord; n: Cardinal);
var k: Cardinal;
begin for k := 0 to n - 1 do Check(MmFrame_Free(a + QWord(k) * 4096) = MM_OK, 'free block'); end;

procedure TestRandom;
var i, j, nh: Integer; a, f0: QWord; sz: Cardinal;
begin
  Setup; f0 := MmFrame_FreeCount; nh := 0; RandSeed := 12345;
  for i := 1 to 1000000 do
  begin
    if (nh < 50) or ((Random(100) < 50) and (nh < 39990)) then
    begin
      case Random(10) of 0..6: sz := 1; 7, 8: sz := 1 + Random(7); else sz := 1 + Random(300); end;
      a := MmFrame_Alloc(sz, MMF_KERNEL or (Random(2) * MMF_ZERO), MMK_KERNEL, Random(8));
      if a <> 0 then begin hAddr[nh] := a; hSize[nh] := sz; Inc(nh); end;
    end
    else
    begin
      j := Random(nh);
      FreeBlock(hAddr[j], hSize[j]);
      hAddr[j] := hAddr[nh - 1]; hSize[j] := hSize[nh - 1]; Dec(nh);
    end;
    if i mod 50000 = 0 then Check(MmFrame_CheckInvariants = 0, 'random invariants @' + IntToStr(i));
  end;
  for i := 0 to nh - 1 do FreeBlock(hAddr[i], hSize[i]);
  Check(MmFrame_CheckInvariants = 0, 'random final inv');
  Check(MmFrame_FreeCount = f0, 'random leak: ' + IntToStr(MmFrame_FreeCount) + ' vs ' + IntToStr(f0));
end;

procedure TestExhaust;
var n, i: Integer; a, big: QWord;
begin
  Setup; n := 0;
  repeat
    a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 0);
    if a <> 0 then begin hAddr[n] := a; Inc(n); end;
  until (a = 0) or (n > 40000);
  Check(MmFrame_FreeCount = 0, 'exhausted: free=0 got ' + IntToStr(MmFrame_FreeCount));
  Check(n > 0, 'allocated some');
  Check(MmFrame_CheckInvariants = 0, 'inv exhausted');
  for i := n - 1 downto 0 do Check(MmFrame_Free(hAddr[i]) = MM_OK, 'free rev');
  Check(MmFrame_CheckInvariants = 0, 'inv after free all');
  big := MmFrame_Alloc(8192, MMF_KERNEL, MMK_KERNEL, 0);   { 32 MiB liên tục: chỉ được nếu gộp buddy đúng }
  Check(big <> 0, 'big block after full free (buddy merge)');
  if big <> 0 then FreeBlock(big, 8192);
end;

procedure TestReserve;
var n: Integer; a: QWord; k: Integer; fc: QWord;
begin
  Setup; n := 0;
  repeat
    a := MmFrame_Alloc(1, 0, MMK_USER_DATA, 1);
    if a <> 0 then begin hAddr[n] := a; Inc(n); end;
  until (a = 0) or (n > 40000);
  fc := MmFrame_FreeCount;
  Check(fc >= 64, 'user stops at reserve, free=' + IntToStr(fc));
  a := MmFrame_Alloc(1, MMF_KERNEL, MMK_PAGETABLE, 0);
  Check(a <> 0, 'kernel can still allocate');
  if a <> 0 then MmFrame_Free(a);
  a := MmFrame_Alloc(4, 0, MMK_USER_DATA, 1);
  Check(a = 0, 'user multi-page refused at reserve');
  for k := 0 to n - 1 do MmFrame_Free(hAddr[k]);
  Check(MmFrame_CheckInvariants = 0, 'inv reserve');
end;

procedure TestZone;
var reg: array[0..2] of QWord; i: Integer; a: QWord; lo, hi: Integer;
begin
  MmPlat_HostSetup(QWord($FFC00000), 8 * 1024 * 1024);
  reg[0] := QWord($FFC00000); reg[1] := 2048; reg[2] := MMR_USABLE;
  MmFrame_Init(@reg, 1, nil, 0); MmFrame_SetStrict(False);
  lo := 0; hi := 0;
  for i := 1 to 300 do
  begin
    a := MmFrame_Alloc(1, MMF_DMA32 or MMF_KERNEL, MMK_DMA, 0);
    Check(a < QWord($100000000), 'DMA32 below 4G');
    if a <> 0 then begin hAddr[i] := a; Inc(lo); end;
  end;
  for i := 301 to 600 do
  begin
    a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 0);
    if a >= QWord($100000000) then Inc(hi);
    hAddr[i] := a;
  end;
  Check(hi > 0, 'normal zone preferred for plain allocs');
  Check(MmFrame_CheckInvariants = 0, 'inv zone');
  for i := 1 to 600 do if hAddr[i] <> 0 then MmFrame_Free(hAddr[i]);
  Check(MmFrame_CheckInvariants = 0, 'inv zone after free');
end;

type TWorker = class(TThread)
  Id: Cardinal; Bad: Integer;
  procedure Execute; override;
end;
procedure TWorker.Execute;
var i, nh: Integer; mine: array[0..499] of QWord; a: QWord; r: Cardinal; k: Byte; o: Cardinal;
begin
  MmPlat_HostSetCore(Id);
  nh := 0; RandSeed := 777 + Id;
  for i := 1 to 300000 do
  begin
    if (nh < 400) and (Random(2) = 0) then
    begin
      a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 10 + Id);
      if a <> 0 then
      begin
        { khung phải là của riêng mình: ghi dấu, đọc lại }
        PQWord(MmPlat_PhysToVirt(a))^ := Id * 1000003 + i;
        mine[nh] := a; Inc(nh);
      end;
    end
    else if nh > 0 then
    begin
      a := mine[nh - 1]; Dec(nh);
      if PQWord(MmPlat_PhysToVirt(a))^ div 1000003 <> Id then Inc(Bad);
      if MmFrame_Info(a, r, k, o) <> MM_OK then Inc(Bad);
      if o <> 10 + Id then Inc(Bad);
      if MmFrame_Free(a) <> MM_OK then Inc(Bad);
    end;
  end;
  while nh > 0 do begin Dec(nh); MmFrame_Free(mine[nh]); end;
end;

procedure TestThreads;
var w: array[0..3] of TWorker; i: Integer; f0: QWord;
begin
  Setup; f0 := MmFrame_FreeCount;
  MmFrame_SetDebug(False);
  for i := 0 to 3 do begin w[i] := TWorker.Create(True); w[i].Id := i; w[i].Bad := 0; end;
  for i := 0 to 3 do w[i].Start;
  for i := 0 to 3 do begin w[i].WaitFor; Check(w[i].Bad = 0, 'thread ' + IntToStr(i) + ' saw corruption'); end;
  Check(MmFrame_CheckInvariants = 0, 'inv after threads');
  Check(MmFrame_FreeCount = f0, 'threads leak: ' + IntToStr(MmFrame_FreeCount) + ' vs ' + IntToStr(f0));
  for i := 0 to 3 do Check(MmFrame_OwnedCount(10 + i) = 0, 'owner count back to 0');
  MmFrame_SetDebug(True);
end;

procedure TestStrict;
var a: QWord; hit: Boolean;
begin
  Setup; MmFrame_SetStrict(True);
  a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 0);
  MmFrame_Free(a);
  hit := False;
  try MmFrame_Free(a); except hit := True; end;
  Check(hit, 'strict: double free panics');
  hit := False;
  try MmFrame_Free(BASE); except hit := True; end;
  Check(hit, 'strict: reserved free panics');
  MmFrame_SetStrict(False);
end;

procedure TestPoison;
var a: QWord; hit: Boolean; p: PByte;
begin
  Setup; MmFrame_SetStrict(True);
  a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 0);
  MmFrame_Free(a);
  p := MmPlat_PhysToVirt(a); p[100] := 1;     { ghi vào khung đã free }
  hit := False;
  try
    repeat a := MmFrame_Alloc(1, MMF_KERNEL, MMK_KERNEL, 0); until a = 0;
  except hit := True; end;
  Check(hit, 'poison: write-after-free detected on reuse');
  MmFrame_SetStrict(False);
end;

begin
  TestBasic;   WriteLn('basic done');
  TestRandom;  WriteLn('random done');
  TestExhaust; WriteLn('exhaust done');
  TestReserve; WriteLn('reserve done');
  TestZone;    WriteLn('zone done');
  TestStrict;  WriteLn('strict done');
  TestPoison;  WriteLn('poison done');
  TestThreads; WriteLn('threads done');
  if fails = 0 then WriteLn('ALL PASS') else begin WriteLn(fails, ' FAILURES'); Halt(1); end;
end.
