program kheap_test;
{$mode objfpc}{$H-}
uses SysUtils, mm_platform, mm_frame, kheap;
const BASE = QWord($40000000); BYTES = QWord(32) * 1024 * 1024;
var fails: Integer = 0;
procedure Check(c: Boolean; const m: string);
begin if not c then begin Inc(fails); if fails < 30 then WriteLn('FAIL: ', m); end; end;
procedure Setup;
var reg: array[0..2] of QWord;
begin
  MmPlat_HostSetup(BASE, BYTES);
  reg[0] := BASE; reg[1] := BYTES div 4096; reg[2] := MMR_USABLE;
  MmFrame_Init(@reg, 1, nil, 0); MmFrame_SetStrict(False);
  Kheap_ResetForTest;
end;
type TRec = record p: PByte; n: QWord; seed: Byte; tag: Cardinal; end;
var recs: array[0..4999] of TRec;
procedure FillRec(var r: TRec);
var i: QWord;
begin for i := 0 to r.n - 1 do r.p[i] := Byte((i * 31 + r.seed) and 255); end;
function CheckRec(const r: TRec): Boolean;
var i: QWord;
begin Result := True; for i := 0 to r.n - 1 do if r.p[i] <> Byte((i * 31 + r.seed) and 255) then begin Result := False; Exit; end; end;

procedure TestBasic;
var p, q: PByte; free0: QWord; r: Integer;
begin
  Setup; free0 := MmFrame_FreeCount;
  Check(Kheap_Alloc(0, 0, False) = nil, 'size 0 -> nil');
  p := Kheap_Alloc(10, 7, True);
  Check(p <> nil, 'alloc'); Check((QWord(p) and 15) = 0, 'aligned 16');
  Check(Kheap_SizeOf(p) = 10, 'sizeof'); Check(p[9] = 0, 'zeroed');
  Check(Kheap_LiveCount = 1, 'live 1'); Check(Kheap_LiveByTag(7) = 1, 'by tag');
  Check(Kheap_CheckInvariants = 0, 'inv');
  Check(Kheap_Free(p) = KH_OK, 'free');
  Check(Kheap_Free(p) = KH_E_DOUBLE, 'double free');
  Check(Kheap_LiveCount = 0, 'live 0');
  Check(Kheap_Free(nil) = KH_E_BADPTR, 'free nil');
  p := Kheap_Alloc(100, 0, False);
  Check(Kheap_Free(p + 16) = KH_E_BADPTR, 'free interior pointer');
  Check(Kheap_Free(p + 1) = KH_E_BADPTR, 'free unaligned');
  { tràn ghi 1 byte qua cuối khối }
  p[100] := 0;
  Check(Kheap_CheckInvariants <> 0, 'invariants see overrun');
  Check(Kheap_Free(p) = KH_E_OVERRUN, 'overrun reported on free');
  Check(Kheap_CheckInvariants = 0, 'inv after overrun freed');
  { khối lớn }
  p := Kheap_Alloc(100000, 1, True);
  Check(p <> nil, 'large'); Check(p[99999] = 0, 'large zero'); Check(Kheap_SizeOf(p) = 100000, 'large size');
  p[100000] := 1;
  Check(Kheap_Free(p) = KH_E_OVERRUN, 'large overrun');
  p := Kheap_Alloc(5000, 1, False); Check(Kheap_Free(p) = KH_OK, 'mid size');
  Check(Kheap_Alloc(QWord(1) shl 41, 0, False) = nil, 'absurd size');
  Check(Kheap_CheckInvariants = 0, 'inv end');
  Check(Kheap_LiveCount = 0, 'no live'); Check(Kheap_FramesHeld >= 0, 'frames');
end;

procedure TestRandom;
var i, k, step, n, live: Integer; sz: QWord; free0: QWord;
begin
  Setup; free0 := MmFrame_FreeCount; live := 0;
  FillChar(recs, SizeOf(recs), 0);
  for step := 1 to 60000 do begin
    k := Random(5000);
    if recs[k].p = nil then begin
      case Random(10) of
        0..6: sz := 1 + Random(1900);
        7..8: sz := 1900 + Random(6000);
      else sz := 8000 + Random(120000); end;
      recs[k].p := Kheap_Alloc(sz, Random(5), Random(2) = 0);
      if recs[k].p <> nil then begin recs[k].n := sz; recs[k].seed := Random(256); FillRec(recs[k]); Inc(live); end;
    end else begin
      Check(CheckRec(recs[k]), 'content intact step ' + IntToStr(step));
      Check(Kheap_SizeOf(recs[k].p) = recs[k].n, 'sizeof');
      Check(Kheap_Free(recs[k].p) = KH_OK, 'free ok'); recs[k].p := nil; Dec(live);
    end;
    if step mod 1500 = 0 then begin
      Check(Kheap_CheckInvariants = 0, 'invariants step ' + IntToStr(step));
      Check(Kheap_LiveCount = QWord(live), 'live count');
    end;
  end;
  for k := 0 to 4999 do if recs[k].p <> nil then begin Check(CheckRec(recs[k]), 'final content'); Check(Kheap_Free(recs[k].p) = KH_OK, 'final free'); end;
  Check(Kheap_LiveCount = 0, 'all freed'); Check(Kheap_CheckInvariants = 0, 'inv final');
  Check(MmFrame_CheckInvariants = 0, 'mm_frame inv');
  { mỗi cỡ giữ lại tối đa một slab rỗng để không thrash; mọi khung còn lại phải về mm_frame }
  Check(Kheap_FramesHeld <= 6 * 4, 'kheap keeps at most one empty slab per class: ' + IntToStr(Kheap_FramesHeld));
  Check(free0 - MmFrame_FreeCount = Kheap_FramesHeld, 'frames missing from mm_frame equal kheap holdings: ' + IntToStr(free0 - MmFrame_FreeCount));
end;

procedure TestOom;
var held: array[0..40000] of PByte; n, i: Integer; p: PByte; free0: QWord;
begin
  Setup; free0 := MmFrame_FreeCount; n := 0;
  repeat p := Kheap_Alloc(60000, 0, False); if p <> nil then begin held[n] := p; Inc(n); end; until p = nil;
  Check(n > 10, 'allocated until OOM');
  Check(Kheap_CheckInvariants = 0, 'inv at oom');
  for i := 0 to n - 1 do Check(Kheap_Free(held[i]) = KH_OK, 'free after oom');
  Check(Kheap_LiveCount = 0, 'nothing left');
  p := Kheap_Alloc(100, 0, False);
  Check(p <> nil, 'allocation works again after OOM');
  Kheap_Free(p);
  Check(Kheap_CheckInvariants = 0, 'inv after oom');
  Check(free0 - MmFrame_FreeCount = Kheap_FramesHeld, 'oom accounting');
end;

procedure TestDebug;
var p: PByte; i: Integer; hits0: QWord;
begin
  Setup; Kheap_SetDebug(True);
  p := Kheap_Alloc(100, 0, False);
  Check(p[0] = $CD, 'new memory poisoned');
  Kheap_Free(p);
  Check(p[5] = $DD, 'freed memory poisoned');
  hits0 := Kheap_UseAfterFreeHits;
  p[5] := 1;                                   { ghi vào khối đã free }
  p := Kheap_Alloc(100, 0, False);             { cùng slot được cấp lại }
  Check(Kheap_UseAfterFreeHits = hits0 + 1, 'use-after-free caught');
  Kheap_Free(p); Kheap_SetDebug(False);
end;

begin
  Randomize; RandSeed := 20261221;
  TestBasic; TestRandom; TestOom; TestDebug;
  if fails = 0 then WriteLn('kheap_test: all passed') else begin WriteLn('kheap_test: ', fails, ' failures'); Halt(1); end;
end.
