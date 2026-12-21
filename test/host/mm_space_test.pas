program mm_space_test;
{$mode objfpc}{$H-}
uses SysUtils, mm_platform, mm_frame, mm_arch, mm_space;
const BASE = QWord($40000000); BYTES = QWord(64) * 1024 * 1024; B0 = QWord($10000); NP = 4096;
var fails: Integer = 0;
procedure Check(c: Boolean; const m: string);
begin if not c then begin Inc(fails); if fails < 40 then WriteLn('FAIL: ', m); end; end;

procedure Setup;
var reg: array[0..2] of QWord; pin: array[0..1] of QWord;
begin
  MmPlat_HostSetup(BASE, BYTES);
  reg[0] := BASE; reg[1] := BYTES div 4096; reg[2] := MMR_USABLE;
  pin[0] := BASE div 4096 + 4000; pin[1] := 2;
  MmFrame_Init(@reg, 1, @pin, 1);
  MmFrame_SetStrict(False);
  MmArchFailSetLeafIn := -1;
end;
function PA(i: Integer): QWord; begin Result := B0 + QWord(i) * 4096; end;

{ ---- mô hình tham chiếu ---- }
type TModel = record kind: array[0..NP-1] of Integer; fid: array[0..NP-1] of Integer; end;
var M: array[0..1] of TModel; Cont: array[0..400000] of PByte; NextId: Integer = 1; Sp: array[0..1] of Pointer;
function Fam(k: Integer): Integer;
begin
  case k of 0,1: Result := 1; 2,3,4: Result := 2; 5: Result := 3; 6: Result := 4; 7: Result := 5; else Result := 6; end;
end;
function Rnd(n: Integer): Integer; begin Result := Random(n); end;
function FreeRun(s, idx, n: Integer): Boolean;
var i: Integer;
begin
  Result := True;
  for i := idx to idx + n - 1 do if (i >= NP) or (M[s].kind[i] >= 0) then Result := False;
end;
function FirstFit(s, n: Integer): Integer;
var i: Integer;
begin
  for i := 0 to NP - n do if FreeRun(s, i, n) then begin Result := i; Exit; end;
  Result := -1;
end;
function Covered(s, idx, n: Integer; shareable: Boolean): Boolean;
var i: Integer;
begin
  Result := True;
  for i := idx to idx + n - 1 do begin
    if M[s].kind[i] < 0 then Result := False
    else if shareable and not (M[s].kind[i] in [2,3,4,5]) then Result := False;
  end;
end;
procedure Verify(step: Integer; full: Boolean);
var s, i, lim: Integer; ph, ph2: QWord; k: Byte; r: Integer;
begin
  if full then lim := NP - 1 else lim := 255;
  for s := 0 to 1 do begin
    Check(Space_CheckInvariants(Sp[s]) = 0, 'invariants step ' + IntToStr(step));
    for i := 0 to lim do begin
      r := Space_Resolve(Sp[s], PA(i), ph, k);
      if M[s].kind[i] < 0 then Check(r = SP_E_FAULT, 'resolve unmapped page ' + IntToStr(i) + ' step ' + IntToStr(step))
      else begin
        Check((r = SP_OK) and (k = M[s].kind[i]), 'resolve kind page ' + IntToStr(i) + ' step ' + IntToStr(step));
        if (M[s].kind[i] <> VMA_GUARD) and (r = SP_OK) then Check(ph <> 0, 'phys nonzero');
      end;
    end;
  end;
  { cùng fid giữa hai không gian thì cùng khung }
  for i := 0 to lim do
    if (M[0].kind[i] >= 0) and (M[0].kind[i] <> 8) and (M[1].kind[i] >= 0) and (M[1].kind[i] <> 8) and (M[0].fid[i] = M[1].fid[i]) then begin
      Space_Resolve(Sp[0], PA(i), ph, k); Space_Resolve(Sp[1], PA(i), ph2, k);
      Check(ph = ph2, 'shared fid => same frame');
    end;
end;
procedure ContentCheck(step: Integer);
var s, i: Integer; buf: array[0..4095] of Byte; z: array[0..4095] of Byte;
begin
  FillChar(z, 4096, 0);
  for s := 0 to 1 do
    for i := 0 to 300 do
      if (M[s].kind[i] >= 0) and (M[s].kind[i] <> 8) then begin
        if Space_CopyFromUser(Sp[s], @buf, PA(i), 4096) <> SP_OK then begin Check(False, 'copyfrom mapped page'); Continue; end;
        if Cont[M[s].fid[i]] = nil then Check(CompareByte(buf, z, 4096) = 0, 'zero page content step ' + IntToStr(step))
        else Check(CompareByte(buf, Cont[M[s].fid[i]]^, 4096) = 0, 'content mismatch page ' + IntToStr(i) + ' step ' + IntToStr(step));
      end;
end;
procedure ModelClear(s, idx, n: Integer);
var i: Integer;
begin for i := idx to idx + n - 1 do begin M[s].kind[i] := -1; M[s].fid[i] := 0; end; end;

procedure TestRandom;
var step, s, o, idx, n, kind, i, r, j: Integer; va: QWord; exp, want: Integer; buf: array[0..12287] of Byte; off, len: Integer; ok: Boolean; free0: QWord;
begin
  Setup; free0 := MmFrame_FreeCount;
  FillChar(M, SizeOf(M), 0);
  for s := 0 to 1 do for i := 0 to NP - 1 do begin M[s].kind[i] := -1; M[s].fid[i] := 0; end;
  for s := 0 to 1 do Check(Space_Create(7 + s, 1000000, Sp[s]) = SP_OK, 'create');
  for step := 1 to 30000 do begin
    s := Rnd(2); o := Rnd(100);
    if o < 30 then begin                                  { MapAnon }
      n := 1 + Rnd(8); kind := Rnd(9);
      if kind in [5,6,7] then kind := 2;
      if Rnd(2) = 0 then begin
        r := Space_MapAnon(Sp[s], 0, n, kind, 0, va);
        idx := FirstFit(s, n);
        Check(r = SP_OK, 'mapanon firstfit r=' + IntToStr(r));
        if r = SP_OK then begin
          Check((idx >= 0) and (va = PA(idx)), 'first-fit address step ' + IntToStr(step));
          idx := Integer((va - B0) shr 12);
          for i := idx to idx + n - 1 do begin M[s].kind[i] := kind; if kind <> 8 then begin M[s].fid[i] := NextId; Inc(NextId); end; end;
        end;
      end else begin
        idx := Rnd(120);
        r := Space_MapAnon(Sp[s], PA(idx), n, kind, 0, va);
        if FreeRun(s, idx, n) then Check(r = SP_OK, 'mapanon fixed free') else Check(r = SP_E_OVERLAP, 'mapanon fixed overlap');
        if r = SP_OK then for i := idx to idx + n - 1 do begin M[s].kind[i] := kind; if kind <> 8 then begin M[s].fid[i] := NextId; Inc(NextId); end; end;
      end;
    end else if o < 50 then begin                         { Unmap }
      idx := Rnd(128); n := 1 + Rnd(16);
      Check(Space_Unmap(Sp[s], PA(idx), n) = SP_OK, 'unmap');
      ModelClear(s, idx, n);
    end else if o < 62 then begin                         { Protect }
      idx := Rnd(128); n := 1 + Rnd(8); kind := Rnd(9);
      ok := Covered(s, idx, n, False);
      if ok then for i := idx to idx + n - 1 do if Fam(M[s].kind[i]) <> Fam(kind) then ok := False;
      r := Space_Protect(Sp[s], PA(idx), n, kind);
      if ok then begin Check(r = SP_OK, 'protect ok'); for i := idx to idx + n - 1 do M[s].kind[i] := kind; end
      else Check((r = SP_E_FAULT) or (r = SP_E_KIND), 'protect refused r=' + IntToStr(r));
    end else if o < 72 then begin                         { MapShared s <- 1-s }
      idx := Rnd(128); n := 1 + Rnd(4);
      r := Space_MapShared(Sp[s], Sp[1 - s], PA(idx), n, 0, va);
      if Covered(1 - s, idx, n, True) then begin
        Check(r = SP_OK, 'mapshared ok r=' + IntToStr(r));
        if r = SP_OK then begin
          j := FirstFit(s, n); { đã map rồi, nên tìm lại chỗ qua va }
          j := Integer((va - B0) shr 12);
          for i := 0 to n - 1 do begin
            Check(M[s].kind[j + i] < 0, 'shared target was free');
            M[s].kind[j + i] := VMA_SHARED; M[s].fid[j + i] := M[1 - s].fid[idx + i];
          end;
        end;
      end else Check(r = SP_E_FAULT, 'mapshared refused r=' + IntToStr(r));
    end else begin                                        { copy }
      idx := Rnd(130); off := Rnd(4096); len := 1 + Rnd(12000);
      for i := 0 to len - 1 do buf[i] := Rnd(256);
      n := ((off + len + 4095) div 4096);
      ok := True;
      for i := idx to idx + n - 1 do if (M[s].kind[i] < 0) or not (M[s].kind[i] in [2,3,4,5]) then ok := False;
      if Rnd(2) = 0 then begin
        r := Space_CopyToUser(Sp[s], PA(idx) + off, @buf, len);
        if ok then begin
          Check(r = SP_OK, 'copyto ok');
          for i := 0 to len - 1 do begin
            j := (off + i) div 4096 + idx;
            if Cont[M[s].fid[j]] = nil then begin GetMem(Cont[M[s].fid[j]], 4096); FillChar(Cont[M[s].fid[j]]^, 4096, 0); end;
            Cont[M[s].fid[j]][(off + i) mod 4096] := buf[i];
          end;
        end else Check(r = SP_E_FAULT, 'copyto refused r=' + IntToStr(r));
      end else begin
        ok := True;
        for i := idx to idx + n - 1 do if (M[s].kind[i] < 0) or (M[s].kind[i] = 8) then ok := False;
        FillChar(buf, SizeOf(buf), $5A);
        r := Space_CopyFromUser(Sp[s], @buf, PA(idx) + off, len);
        if ok then Check(r = SP_OK, 'copyfrom ok')
        else begin Check(r = SP_E_FAULT, 'copyfrom refused'); for i := 0 to len - 1 do if buf[i] <> $5A then begin Check(False, 'partial copy on fault'); Break; end; end;
      end;
    end;
    Verify(step, step mod 1000 = 0);
    if step mod 500 = 0 then ContentCheck(step);
  end;
  for s := 0 to 1 do begin Check(Space_Destroy(Sp[s]) = SP_OK, 'destroy'); Check(Space_Destroy(Sp[s]) = SP_E_BADSPACE, 'double destroy'); end;
  Check(MmFrame_CheckInvariants = 0, 'mm_frame invariants after random');
  Check(MmFrame_FreeCount = free0, 'no frame leak after random: ' + IntToStr(free0 - MmFrame_FreeCount));
  for i := 0 to High(Cont) do if Cont[i] <> nil then begin FreeMem(Cont[i]); Cont[i] := nil; end;
end;

procedure TestRange;
var top: QWord;
begin
  top := QWord(1) shl 47;
  Check(SpaceRangeOk(B0, 4096), 'ok basic');
  Check(not SpaceRangeOk(0, 4096), 'below bottom');
  Check(SpaceRangeOk(top - 4096, 4096), 'last page');
  Check(not SpaceRangeOk(top - 4096, 4097), 'one past top');
  Check(not SpaceRangeOk(top, 1), 'at top');
  Check(SpaceRangeOk(top, 0), 'empty at top');
  Check(not SpaceRangeOk(QWord($FFFFFFFFFFFFF000), 4096), 'kernel address');
  Check(not SpaceRangeOk(B0, QWord($FFFFFFFFFFFFFFFF)), 'len max');
  Check(not SpaceRangeOk(top - 4096, QWord($FFFFFFFFFFFFF001)), 'wrap');
  Check(not SpacePagesOk(B0, 0), 'zero pages');
  Check(not SpacePagesOk(B0, SP_MAX_CALL_PAGES + 1), 'too many pages');
  Check(not SpacePagesOk(B0, QWord(1) shl 60), 'pages shl overflow');
  Check(not SpacePagesOk(B0 + 1, 1), 'unaligned');
  Check(SpacePagesOk(top - QWord(SP_MAX_CALL_PAGES) * 4096, SP_MAX_CALL_PAGES), 'max call at top');
  Check(not SpacePagesOk(top - QWord(SP_MAX_CALL_PAGES - 1) * 4096, SP_MAX_CALL_PAGES), 'max call over top');
end;

procedure TestEdgeAndErrors;
var s: Pointer; va: QWord; free0: QWord; r: Integer; top: QWord; ph: QWord; k: Byte; len: QWord; buf: array[0..63] of Byte; i: Integer;
begin
  Setup; free0 := MmFrame_FreeCount; top := QWord(1) shl 47;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  Check(Space_MapAnon(s, top - 4096, 2, VMA_DATA, 0, va) = SP_E_RANGE, 'map over top');
  Check(Space_MapAnon(s, QWord($FFFFFFFFFFFFF000), 1, VMA_DATA, 0, va) = SP_E_RANGE, 'map kernel');
  Check(Space_MapAnon(s, B0 + 1, 1, VMA_DATA, 0, va) = SP_E_RANGE, 'unaligned hint');
  Check(Space_MapAnon(s, 0, 0, VMA_DATA, 0, va) = SP_E_RANGE, 'zero pages');
  Check(Space_MapAnon(s, 0, 1, VMA_MMIO, 0, va) = SP_E_KIND, 'anon mmio refused');
  Check(Space_MapAnon(s, 0, 1, 77, 0, va) = SP_E_KIND, 'bad kind');
  Check(Space_MapAnon(s, top - 4096, 1, VMA_DATA, 0, va) = SP_OK, 'last page ok');
  Check(Space_Unmap(s, top - 4096, 2) = SP_E_RANGE, 'unmap over top');
  Check(Space_Unmap(s, top - 4096, 1) = SP_OK, 'unmap last');
  Check(Space_CopyFromUser(s, @buf, top - 8, 64) = SP_E_RANGE, 'copy over top');
  Check(Space_CopyFromUser(s, @buf, QWord($FFFFFFFFFFFFFFF0), 64) = SP_E_RANGE, 'copy wrap');
  Check(Space_CopyFromUser(s, @buf, B0, 0) = SP_OK, 'copy zero');
  { W^X: CODE đọc được, không ghi được; RODATA như vậy }
  Check(Space_MapAnon(s, B0, 1, VMA_CODE, 0, va) = SP_OK, 'code');
  Check(Space_MapAnon(s, B0 + 4096, 1, VMA_RODATA, 0, va) = SP_OK, 'rodata');
  Check(Space_MapAnon(s, B0 + 8192, 1, VMA_GUARD, 0, va) = SP_OK, 'guard');
  Check(Space_MapAnon(s, B0 + 12288, 1, VMA_DATA, 0, va) = SP_OK, 'data');
  Check(Space_CopyToUser(s, B0, @buf, 8) = SP_E_FAULT, 'write to code refused');
  Check(Space_CopyToUser(s, B0 + 4096, @buf, 8) = SP_E_FAULT, 'write to rodata refused');
  Check(Space_CopyFromUser(s, @buf, B0, 8) = SP_OK, 'read code');
  Check(Space_CopyFromUser(s, @buf, B0 + 8192, 8) = SP_E_FAULT, 'read guard refused');
  Check(Space_CopyFromUser(s, @buf, B0 + 8192 - 4, 8) = SP_E_FAULT, 'read across into guard refused');
  { đổi quyền: CODE<->RODATA được, CODE->DATA không }
  Check(Space_Protect(s, B0, 1, VMA_RODATA) = SP_OK, 'code->rodata');
  Check(Space_Protect(s, B0, 2, VMA_CODE) = SP_OK, 'rodata->code over two');
  Check(Space_Protect(s, B0, 1, VMA_DATA) = SP_E_KIND, 'code->data refused (W^X family)');
  Check(Space_Protect(s, B0, 4, VMA_CODE) = SP_E_KIND, 'protect across families refused');
  Check(Space_Protect(s, B0 + 65536, 1, VMA_CODE) = SP_E_FAULT, 'protect unmapped');
  Check(Space_CheckInvariants(s) = 0, 'invariants');
  { UserStringLen }
  FillChar(buf, 64, 65); buf[10] := 0;
  Check(Space_CopyToUser(s, B0 + 12288 + 4090, @buf, 11) = SP_E_FAULT, 'string straddles into unmapped');
  Check(Space_CopyToUser(s, B0 + 12288, @buf, 11) = SP_OK, 'write string');
  Check((Space_UserStringLen(s, B0 + 12288, 100, len) = SP_OK) and (len = 10), 'strlen 10');
  Check(Space_UserStringLen(s, B0 + 12288, 10, len) = SP_E_RANGE, 'no NUL within max');
  Check((Space_UserStringLen(s, B0 + 12288 + 10, 100, len) = SP_OK) and (len = 0), 'empty string');
  FillChar(buf, 64, 66); Check((Space_CopyToUser(s, B0 + 12288 + 4000, @buf, 64) = SP_OK) and (Space_CopyToUser(s, B0 + 12288 + 4064, @buf, 32) = SP_OK), 'fill page tail');
  Check(Space_UserStringLen(s, B0 + 12288 + 4000, 4000, len) = SP_E_FAULT, 'string runs off the end of mapping');
  Check(Space_UserStringLen(s, B0, 0, len) = SP_E_RANGE, 'maxlen 0');
  Check(Space_UserStringLen(s, QWord($FFFFFFFFFFFFFFFF), 8, len) = SP_E_RANGE, 'strlen kernel addr');
  { MMIO / DMA }
  Check(Space_MapPhys(s, 0, $FEE00000, 1, VMA_MMIO, va) = SP_OK, 'mmio');
  Check(Space_CopyFromUser(s, @buf, va, 8) = SP_E_FAULT, 'mmio not copyable from kernel');
  Check(Space_MapPhys(s, 0, BASE + 8*4096*1024, 1, VMA_MMIO, va) = SP_E_KIND, 'mmio onto managed RAM refused');
  Check(Space_MapPhys(s, 0, B0, 1, VMA_DMA, va) = SP_E_KIND, 'dma on non-frame refused');
  Check(Space_CheckInvariants(s) = 0, 'invariants mmio');
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'leak after edge test: ' + IntToStr(free0 - MmFrame_FreeCount));
end;

procedure TestDma;

var s: Pointer; va: QWord; free0, f: QWord; ph: QWord; k: Byte; rf0, ow0: Cardinal;
begin
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  f := MmFrame_Alloc(4, MMF_ZERO, MMK_DMA, 1);
  Check(f <> 0, 'dma alloc');
  Check(Space_MapPhys(s, 0, f, 4, VMA_DMA, va) = SP_OK, 'map dma');
  Check(Space_CheckInvariants(s) = 0, 'invariants dma');
  Check((Space_Resolve(s, va + 4096, ph, k) = SP_OK) and (ph = f + 4096) and (k = VMA_DMA), 'dma resolve');
  Check(Space_Unmap(s, va, 4) = SP_OK, 'unmap dma frees frames');
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'dma leak: ' + IntToStr(free0 - MmFrame_FreeCount));
  { khung caller cấp bị Space nhận khi MapFixed, và không bị free khi map hỏng }
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create2');
  f := MmFrame_Alloc(1, MMF_ZERO, MMK_USER_DATA, 1);
  Check(Space_MapFixed(s, B0, 1, VMA_DATA, @f) = SP_OK, 'mapfixed adopt');
  Check(Space_MapFixed(s, B0, 1, VMA_DATA, @f) = SP_E_OVERLAP, 'mapfixed overlap');
  Check(MmFrame_Info(f, rf0, k, ow0) = MM_OK, 'adopted frame still owned');
  Check(Space_Destroy(s) = SP_OK, 'destroy2');
  Check(MmFrame_FreeCount = free0, 'adopt leak');
end;

procedure TestFailures;
var s: Pointer; va: QWord; free0, used0, u1: QWord; k, nv: Cardinal; r: Integer; pfx: QWord; held: array[0..20000] of QWord; nh, i: Integer;
begin
  { (1) lỗi SetLeaf ở mỗi vị trí k: không để lại VMA, không rò, bất biến giữ }
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  Check(Space_MapAnon(s, B0, 1, VMA_DATA, 0, va) = SP_OK, 'seed');   { đã có bảng trung gian }
  for k := 0 to 6 do begin
    nv := Space_VmaCount(s); used0 := Space_FramesUsed(s);
    MmArchFailSetLeafIn := k;
    r := Space_MapAnon(s, 0, 5, VMA_DATA, 0, va);
    MmArchFailSetLeafIn := -1;
    if k < 5 then begin
      Check(r = SP_E_NOMEM, 'injected failure at ' + IntToStr(k) + ' r=' + IntToStr(r));
      Check(Space_VmaCount(s) = nv, 'no VMA left behind');
      Check(Space_FramesUsed(s) = used0, 'frames used unchanged after failed map');
    end else begin
      Check(r = SP_OK, 'no failure when k >= pages');
      Check(Space_Unmap(s, va, 5) = SP_OK, 'cleanup');
    end;
    Check(Space_CheckInvariants(s) = 0, 'invariants after injected failure');
  end;
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'leak after injected failures: ' + IntToStr(free0 - MmFrame_FreeCount));
  { (2) hạn mức }
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 12, s) = SP_OK, 'create limited');
  Check(Space_MapAnon(s, B0, 4, VMA_DATA, 0, va) = SP_OK, 'within limit');
  used0 := Space_FramesUsed(s);
  Check(Space_MapAnon(s, B0 + 65536, 20, VMA_DATA, 0, va) = SP_E_LIMIT, 'over limit');
  Check(Space_FramesUsed(s) = used0, 'limit failure rolled back');
  Check(Space_VmaCount(s) = 1, 'no VMA from failed map');
  Check(Space_CheckInvariants(s) = 0, 'invariants after limit');
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'leak after limit');
  { (3) hết khung thật }
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, QWord(1) shl 40, s) = SP_OK, 'create');
  nh := 0;
  repeat pfx := MmFrame_Alloc(1, 0, MMK_KERNEL, 99); if pfx <> 0 then begin held[nh] := pfx; Inc(nh); end; until (pfx = 0) or (nh >= 20000);
  while (nh > 0) and (MmFrame_FreeCount < 3) do begin Dec(nh); MmFrame_Free(held[nh]); end;
  r := Space_MapAnon(s, 0, 1000, VMA_DATA, 0, va);
  Check(r = SP_E_NOMEM, 'out of frames r=' + IntToStr(r));
  Check(Space_VmaCount(s) = 0, 'no VMA after OOM');
  Check(Space_CheckInvariants(s) = 0, 'invariants after OOM');
  for i := 0 to nh - 1 do MmFrame_Free(held[i]);
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'leak after OOM');
end;

procedure TestCapacity;
var s: Pointer; va: QWord; i: Integer; r: Integer; free0: QWord;
begin
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  for i := 0 to SP_MAX_VMAS - 3 do Check(Space_MapAnon(s, PA(i * 2), 1, VMA_DATA, 0, va) = SP_OK, 'fill');   { cách trang để không dính nhau }
  Check(Space_VmaCount(s) = SP_MAX_VMAS - 2, 'count');
  Check(Space_MapAnon(s, PA(2000), 4, VMA_DATA, 0, va) = SP_OK, 'one more');
  Check(Space_MapAnon(s, PA(2100), 1, VMA_DATA, 0, va) = SP_OK, 'last slot');
  Check(Space_VmaCount(s) = SP_MAX_VMAS, 'full');
  Check(Space_MapAnon(s, PA(2200), 1, VMA_DATA, 0, va) = SP_E_LIMIT, 'vma cap on map');
  Check(Space_Unmap(s, PA(2001), 2) = SP_E_LIMIT, 'split needs a slot');
  Check(Space_Protect(s, PA(2001), 2, VMA_STACK) = SP_E_LIMIT, 'protect split needs slots');
  Check(Space_CheckInvariants(s) = 0, 'invariants at cap');
  Check(Space_Unmap(s, PA(2100), 1) = SP_OK, 'unmap whole VMA needs no slot');
  Check(Space_Unmap(s, PA(2001), 2) = SP_OK, 'split now fits');
  Check(Space_CheckInvariants(s) = 0, 'invariants after split');
  Check(Space_Destroy(s) = SP_OK, 'destroy');
  Check(MmFrame_FreeCount = free0, 'leak');
end;

procedure TestImage;
var s: Pointer; va, ph: QWord; free0: QWord; buf: array[0..9999] of Byte; chk: array[0..9999] of Byte; i: Integer; k: Byte; root: QWord;
begin
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  root := Space_Root(s);
  Check(Space_FromRoot(root) = s, 'lookup by root');
  Check(Space_FromRoot(root + 4096) = nil, 'lookup miss');
  for i := 0 to 9999 do buf[i] := (i * 7) and 255;
  { đoạn bắt đầu giữa trang, vắt qua 3 trang }
  Check(Space_MapImage(s, B0, 3, VMA_CODE, 100, @buf, 9999) = SP_OK, 'image code');
  Check(Space_CopyFromUser(s, @chk, B0 + 100, 9999) = SP_OK, 'read back image');
  Check(CompareByte(buf, chk, 9999) = 0, 'image bytes');
  Check(Space_CopyFromUser(s, @chk, B0, 100) = SP_OK, 'head of page');
  for i := 0 to 99 do if chk[i] <> 0 then Check(False, 'bytes before skip are zero');
  Check(Space_CopyToUser(s, B0, @buf, 4) = SP_E_FAULT, 'code stays read-only');
  Check(Space_MapImage(s, B0, 1, VMA_DATA, 0, @buf, 10) = SP_E_OVERLAP, 'image overlap');
  Check(Space_MapImage(s, B0 + 65536, 1, VMA_DATA, 0, @buf, 4097) = SP_E_RANGE, 'data longer than pages');
  Check(Space_MapImage(s, B0 + 65536, 1, VMA_DATA, 4000, @buf, 200) = SP_E_RANGE, 'skip+len beyond pages');
  Check(Space_MapImage(s, B0 + 65536, 1, VMA_STACK, 0, @buf, 1) = SP_E_KIND, 'image kind');
  Check(Space_MapImage(s, B0 + 65536, 1, VMA_DATA, 0, @buf, 0) = SP_OK, 'empty image page (bss)');
  Check(Space_CheckInvariants(s) = 0, 'invariants');
  { Release: bỏ header, gốc và lá còn nguyên để đường cũ huỷ }
  Check(Space_Release(s) = SP_OK, 'release');
  Check(Space_FromRoot(root) = nil, 'deregistered');
  Check(Space_Release(s) = SP_E_BADSPACE, 'double release');
  Check(Space_Root(s) = 0, 'root of released');
  MmArch_FreeRoot(root);
end;

procedure TestSharedHint;
var a, b: Pointer; va, vb, freed: QWord; free0: QWord; x: Byte; y: Byte;
begin
  Setup; free0 := MmFrame_FreeCount;
  Check(Space_Create(1, 100000, a) = SP_OK, 'create a');
  Check(Space_Create(2, 100000, b) = SP_OK, 'create b');
  Check(Space_MapAnon(a, B0, 3, VMA_HEAP, 0, va) = SP_OK, 'a heap');
  x := 77; Check(Space_CopyToUser(a, B0 + 4096, @x, 1) = SP_OK, 'write a');
  Check(Space_MapShared(b, a, B0, 3, PA(100), vb) = SP_OK, 'shared at hint');
  Check(vb = PA(100), 'hint honoured');
  Check(Space_MapShared(b, a, B0, 3, PA(101), vb) = SP_E_OVERLAP, 'hint overlap');
  Check(Space_MapShared(b, a, B0, 3, PA(100) + 1, vb) = SP_E_RANGE, 'hint unaligned');
  Check((Space_CopyFromUser(b, @y, PA(101), 1) = SP_OK) and (y = 77), 'b sees a''s write');
  Check((Space_UnmapEx(a, B0, 3, freed) = SP_OK) and (freed = 3), 'unmapex counts');
  Check((Space_CopyFromUser(b, @y, PA(101), 1) = SP_OK) and (y = 77), 'b keeps frames after a unmaps');
  Check(Space_CheckInvariants(a) = 0, 'inv a'); Check(Space_CheckInvariants(b) = 0, 'inv b');
  Check(Space_Destroy(a) = SP_OK, 'destroy a'); Check(Space_Destroy(b) = SP_OK, 'destroy b');
  Check(MmFrame_FreeCount = free0, 'shared leak');
end;

procedure TestDebugHook;
var s: Pointer; va: QWord; v0: QWord; stray: QWord;
begin
  Setup;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  Check(Space_MapAnon(s, B0, 2, VMA_DATA, 0, va) = SP_OK, 'map');
  v0 := Space_Violations;
  Space_DebugCheck(s, 'clean');
  Check(Space_Violations = v0, 'clean space reports nothing');
  { một lá bị gỡ sau lưng mm_space: VMA còn, bảng trang mất }
  stray := MmArch_ClearLeaf(Space_Root(s), B0);
  Check(stray <> 0, 'cleared a leaf behind the back');
  Space_DebugCheck(s, 'corrupted');
  Check(Space_Violations > v0, 'hook counts the violation');
  Check(Space_CheckInvariants(s) <> 0, 'invariants see it');
  Space_SetDebug(False);
  v0 := Space_Violations; Space_DebugCheck(s, 'off');
  Check(Space_Violations = v0, 'hook silent when switched off');
  Space_SetDebug(True);
  Writeln;
end;

procedure TestActivate;
var s: Pointer;
begin
  Setup;
  Check(Space_Create(1, 100000, s) = SP_OK, 'create');
  MmPlat_HostSetCore(2);
  Check(Space_Activate(s) = SP_OK, 'activate');
  Check(Space_Destroy(s) = SP_E_BUSY, 'destroy while active refused');
  Space_Deactivate(s);
  Check(Space_Destroy(s) = SP_OK, 'destroy after deactivate');
  Check(Space_Activate(s) = SP_E_BADSPACE, 'activate dead space');
  MmPlat_HostSetCore(0);
end;

begin
  Randomize; RandSeed := 20261220;
  TestRange; TestEdgeAndErrors; TestDma; TestFailures; TestCapacity; TestActivate; TestImage; TestSharedHint; TestDebugHook; TestRandom;
  if fails = 0 then WriteLn('mm_space_test: all passed') else begin WriteLn('mm_space_test: ', fails, ' failures'); Halt(1); end;
end.
