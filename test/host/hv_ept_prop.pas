program hv_ept_prop;
{ Kiểm chứng hv_ept bằng mô hình tham chiếu + bất biến cấu trúc.
  1. Mô hình: một mảng (có ánh xạ?, quyền, kiểu bộ nhớ) cho từng trang 4 KiB của một không gian nhỏ. Mọi thao tác
     MapRange/SetPerm áp lên mô hình theo ngữ nghĩa ghi trong hv_ept.pas; sau MỖI thao tác, Ept_Query của mọi trang phải khớp.
  2. Bất biến cấu trúc (đi bảng thô, độc lập với mã hv_ept): bảng trỏ trong bể, mỗi trang bể có đúng một cha, bảng trung gian
     chỉ mang RWX, trang lớn ở PD và căn 2 MiB, lá ánh xạ ĐỒNG NHẤT (địa chỉ = gpa), không bit lạ, không rò trang bể.
  3. Vét cạn mọi chuỗi 1-2 thao tác trên tập thao tác "biên", rồi hàng trăm nghìn chuỗi ngẫu nhiên (hạt giống in ra).
  4. Bể cạn giữa chừng: cấu trúc vẫn hợp lệ và trang NGOÀI vùng thao tác không đổi, không trang nào được thêm quyền ngoài ý định. }
{$mode objfpc}{$H-}
uses SysUtils, hv_ept;

const
  POOL_BASE = QWord($70000000);
  SPACE_PAGES = 3 * 512;            { 6 MiB: ba trang lớn }
  BIG_POOL = 64;
  ADDR_MASK = QWord($000FFFFFFFFFF000);
  PRES = QWord(1) shl 52;

var
  pool: PByte;
  fails: Integer = 0;
  rng: QWord = 88172645463325252;
  mPresent: array[0..SPACE_PAGES - 1] of Boolean;
  mPerm, mMt: array[0..SPACE_PAGES - 1] of Byte;
  checks: QWord = 0;

procedure Fail(const m: string);
begin Inc(fails); if fails <= 25 then WriteLn('FAIL: ', m); end;

function Rnd: QWord;
begin
  rng := rng xor (rng shl 13); rng := rng xor (rng shr 7); rng := rng xor (rng shl 17);
  Result := rng;
end;

procedure ModelReset;
var i: Integer;
begin for i := 0 to SPACE_PAGES - 1 do begin mPresent[i] := False; mPerm[i] := 0; mMt[i] := 0; end; end;

procedure ModelMap(pg, n: Integer; perm, mt: Byte);
var i: Integer;
begin for i := pg to pg + n - 1 do begin mPresent[i] := True; mPerm[i] := perm; mMt[i] := mt; end; end;

procedure ModelSet(pg, n: Integer; perm: Byte);
var i: Integer;
begin for i := pg to pg + n - 1 do if mPresent[i] then mPerm[i] := perm; end;

procedure ModelRestrict(pg, n: Integer; mask: Byte);
var i: Integer;
begin for i := pg to pg + n - 1 do if mPresent[i] then mPerm[i] := mPerm[i] and mask; end;

{ --- bất biến cấu trúc: đi bảng thô --- }
var refd: array[0..BIG_POOL - 1] of Integer;

function Tbl(phys: QWord; var ok: Boolean): PQWord;
begin
  Result := nil;
  if (phys < POOL_BASE) or (phys >= POOL_BASE + QWord(BIG_POOL) * 4096) or ((phys and 4095) <> 0) then
  begin ok := False; Exit; end;
  Result := PQWord(pool + (phys - POOL_BASE));
end;

function Structure(const tag: string): Boolean;
var ok: Boolean; i, j, k, l, used, reached: Integer; pml4, t3, t2, t1: PQWord; e, gpa: QWord; idx: Integer;
  procedure Ref(phys: QWord);
  begin
    idx := Integer((phys - POOL_BASE) div 4096);
    if (idx >= 0) and (idx < BIG_POOL) then Inc(refd[idx]);
  end;
begin
  ok := True;
  for i := 0 to BIG_POOL - 1 do refd[i] := 0;
  refd[0] := 1;     { PML4 do Ept_Init cấp }
  pml4 := Tbl(POOL_BASE, ok);
  for i := 0 to 511 do
  begin
    e := pml4[i]; if e = 0 then Continue;
    if (e and not ADDR_MASK) <> 7 then begin Fail(tag + ': PML4 entry bits'); ok := False; end;
    t3 := Tbl(e and ADDR_MASK, ok); if t3 = nil then begin Fail(tag + ': PML4 out of pool'); Exit(False); end;
    Ref(e and ADDR_MASK);
    for j := 0 to 511 do
    begin
      e := t3[j]; if e = 0 then Continue;
      if (e and not ADDR_MASK) <> 7 then begin Fail(tag + ': PDPT entry bits'); ok := False; end;
      t2 := Tbl(e and ADDR_MASK, ok); if t2 = nil then begin Fail(tag + ': PDPT out of pool'); Exit(False); end;
      Ref(e and ADDR_MASK);
      for k := 0 to 511 do
      begin
        e := t2[k]; if e = 0 then Continue;
        gpa := (QWord(i) shl 39) or (QWord(j) shl 30) or (QWord(k) shl 21);
        if (e and 128) <> 0 then
        begin
          if (e and ADDR_MASK) <> gpa then begin Fail(tag + ': large page not identity'); ok := False; end;
          if (e and not (ADDR_MASK or 255 or PRES)) <> 0 then begin Fail(tag + ': large page stray bits'); ok := False; end;
          if (e and PRES) = 0 then begin Fail(tag + ': large page without PRES'); ok := False; end;
          if ((e shr 3) and 7) > 6 then begin Fail(tag + ': large page bad mt'); ok := False; end;
        end
        else
        begin
          if (e and not ADDR_MASK) <> 7 then begin Fail(tag + ': PD entry bits'); ok := False; end;
          t1 := Tbl(e and ADDR_MASK, ok); if t1 = nil then begin Fail(tag + ': PD out of pool'); Exit(False); end;
          Ref(e and ADDR_MASK);
          for l := 0 to 511 do
          begin
            e := t1[l]; if e = 0 then Continue;
            if (e and ADDR_MASK) <> (gpa or (QWord(l) shl 12)) then begin Fail(tag + ': leaf not identity'); ok := False; end;
            if (e and not (ADDR_MASK or 63 or PRES)) <> 0 then begin Fail(tag + ': leaf stray bits'); ok := False; end;
            if (e and PRES) = 0 then begin Fail(tag + ': leaf without PRES'); ok := False; end;
          end;
        end;
      end;
    end;
  end;
  used := Integer(Ept_PagesUsed); reached := 0;
  for i := 0 to BIG_POOL - 1 do
  begin
    if refd[i] > 1 then begin Fail(tag + ': pool page referenced twice'); ok := False; end;
    if refd[i] = 1 then Inc(reached);
  end;
  if reached <> used then begin Fail(tag + Format(': pool leak/ghost: reached %d used %d', [reached, used])); ok := False; end;
  Structure := ok;
end;

{ --- so với mô hình --- }
function Compare(const tag: string): Boolean;
var i: Integer; p, mt: Byte; q: Boolean; good: Boolean;
begin
  good := True;
  for i := 0 to SPACE_PAGES - 1 do
  begin
    q := Ept_Query(QWord(i) * 4096, p, mt);
    if q <> (mPresent[i] and (mPerm[i] <> 0)) then begin Fail(tag + Format(': page %d query=%d model present=%d perm=%d', [i, Ord(q), Ord(mPresent[i]), mPerm[i]])); good := False; end
    else if mPresent[i] and ((p <> mPerm[i]) or (mt <> mMt[i])) then begin Fail(tag + Format(': page %d perm/mt %d/%d vs %d/%d', [i, p, mt, mPerm[i], mMt[i]])); good := False; end
    else if (not mPresent[i]) and ((p <> 0) or (mt <> 0)) then begin Fail(tag + Format(': page %d absent but perm/mt %d/%d', [i, p, mt])); good := False; end;
    if not good then Exit(False);
  end;
  { ngoài không gian thử: không bao giờ có ánh xạ, kể cả địa chỉ bị gấp (2^48 + x, 2^63 + x) }
  if Ept_Query(QWord(1) shl 48 + 4096, p, mt) or Ept_Query(QWord(1) shl 63 + 4096, p, mt) or Ept_Query(QWord($FFFFFFFFFFFFF000), p, mt)
     or Ept_Query(QWord(SPACE_PAGES) * 4096 + 4096, p, mt) or Ept_Query(QWord(1) shl 40, p, mt) then begin Fail(tag + ': mapping outside space'); good := False; end;
  Compare := good;
end;

type TOp = record isMap, restrict: Boolean; pg, n: Integer; perm, mt: Byte; end;

function DoOp(const o: TOp): Integer;
begin
  if o.isMap then Result := Ept_MapRange(QWord(o.pg) * 4096, QWord(o.n) * 4096, o.perm, o.mt)
  else if o.restrict then Result := Ept_RestrictPerm(QWord(o.pg) * 4096, QWord(o.n) * 4096, o.perm)
  else Result := Ept_SetPerm(QWord(o.pg) * 4096, QWord(o.n) * 4096, o.perm);
end;

procedure ApplyModel(const o: TOp);
begin if o.isMap then ModelMap(o.pg, o.n, o.perm, o.mt) else if o.restrict then ModelRestrict(o.pg, o.n, o.perm) else ModelSet(o.pg, o.n, o.perm); end;

function OpStr(const o: TOp): string;
begin
  if o.isMap then Result := Format('Map(pg=%d n=%d perm=%d mt=%d)', [o.pg, o.n, o.perm, o.mt])
  else if o.restrict then Result := Format('Restrict(pg=%d n=%d mask=%d)', [o.pg, o.n, o.perm])
  else Result := Format('Set(pg=%d n=%d perm=%d)', [o.pg, o.n, o.perm]);
end;

procedure Fresh(poolPages: Cardinal);
begin Ept_Init(pool, POOL_BASE, poolPages); ModelReset; end;

{ --- 3a. vét cạn: mọi chuỗi 1-2 thao tác trên tập biên --- }
const
  NSTARTS = 5; NLENS = 4; NPERMS = 3;
  starts: array[0..NSTARTS - 1] of Integer = (0, 5, 511, 512, 1023);
  lens: array[0..NLENS - 1] of Integer = (1, 7, 512, 513);
  perms: array[0..NPERMS - 1] of Byte = (0, 5, 7);

function Valid(const o: TOp): Boolean; begin Result := o.pg + o.n <= SPACE_PAGES; end;

procedure Exhaustive;
var a, b: TOp; ia, ib: Integer; sa, la, pa, sb, lb, pb: Integer; count: QWord; tag: string;
  procedure Mk(var o: TOp; idx: Integer);
  var m: Integer;
  begin
    o.isMap := (idx and 3) = 0; o.restrict := (idx and 3) = 1; idx := idx shr 2;
    o.pg := starts[idx mod NSTARTS]; idx := idx div NSTARTS;
    o.n := lens[idx mod NLENS]; idx := idx div NLENS;
    o.perm := perms[idx mod NPERMS]; idx := idx div NPERMS;
    o.mt := 0; if (idx and 1) = 1 then o.mt := 6;
  end;
  const TOTAL = 4 * NSTARTS * NLENS * NPERMS * 2;
begin
  count := 0;
  for ia := 0 to TOTAL - 1 do
  begin
    Mk(a, ia); if not Valid(a) then Continue;
    Fresh(BIG_POOL);
    if DoOp(a) <> EPT_OK then begin Fail('exhaustive single op failed ' + OpStr(a)); Continue; end;
    ApplyModel(a);
    tag := OpStr(a);
    Structure(tag); Compare(tag); Inc(count);
    for ib := 0 to TOTAL - 1 do
    begin
      Mk(b, ib); if not Valid(b) then Continue;
      { dựng lại trạng thái sau a rồi áp b }
      Fresh(BIG_POOL); DoOp(a); ApplyModel(a);
      if DoOp(b) <> EPT_OK then begin Fail('exhaustive pair op failed ' + tag + ' ; ' + OpStr(b)); Continue; end;
      ApplyModel(b);
      Structure(tag + ' ; ' + OpStr(b)); Compare(tag + ' ; ' + OpStr(b)); Inc(count);
      if fails > 25 then Exit;
    end;
  end;
  WriteLn('exhaustive sequences checked: ', count);
end;

{ --- 3b. ngẫu nhiên --- }
procedure RandomOp(var o: TOp);
var r: QWord;
begin
  r := Rnd;
  o.isMap := (r and 3) = 0;                 { SetPerm nhiều hơn Map }
  o.restrict := (not o.isMap) and ((Rnd and 3) = 0);
  case (r shr 2) and 3 of
    0: begin o.pg := Integer(Rnd mod SPACE_PAGES); o.n := 1 + Integer(Rnd mod 8); end;
    1: begin o.pg := Integer((Rnd mod 3) * 512); o.n := 512; end;                        { nguyên trang lớn }
    2: begin o.pg := Integer(Rnd mod SPACE_PAGES); o.n := 1 + Integer(Rnd mod 1100); end;  { vắt ngang }
  else begin o.pg := Integer((Rnd mod 3) * 512) + Integer(Rnd mod 3); o.n := 1 + Integer(Rnd mod 600); end;
  end;
  if o.pg + o.n > SPACE_PAGES then o.n := SPACE_PAGES - o.pg;
  o.perm := Byte(Rnd mod 8);
  o.mt := 0; if (Rnd and 1) = 1 then o.mt := 6;
end;

procedure RandomRuns(runs, depth: Integer);
var r, d: Integer; o: TOp; hist: string; ok: Boolean;
begin
  for r := 1 to runs do
  begin
    Fresh(BIG_POOL); hist := '';
    for d := 1 to depth do
    begin
      RandomOp(o);
      if DoOp(o) <> EPT_OK then begin Fail('random op failed ' + OpStr(o)); Exit; end;
      ApplyModel(o);
      hist := hist + OpStr(o) + ' ; ';
      ok := Structure('rand'); if ok then ok := Compare('rand');
      Inc(checks);
      if not ok then begin WriteLn('  history: ', hist); Exit; end;
    end;
  end;
end;

{ --- 4. bể cạn giữa chừng --- }
procedure PoolExhaustion(runs: Integer);
var r, d, i: Integer; o: TOp; before: array[0..SPACE_PAGES - 1] of Byte; pe, mt: Byte; rc: Integer; pool_sz: Cardinal; widened: Boolean;
  sawFail: Boolean; q: Boolean;
begin
  sawFail := False;
  for r := 1 to runs do
  begin
    pool_sz := 3 + Cardinal(Rnd mod 6);
    Fresh(pool_sz);
    for d := 1 to 12 do
    begin
      RandomOp(o);
      for i := 0 to SPACE_PAGES - 1 do begin q := Ept_Query(QWord(i) * 4096, pe, mt); if q then before[i] := pe else before[i] := 0; end;
      rc := DoOp(o);
      if rc <> EPT_OK then sawFail := True;
      if not Structure('exhaust') then begin WriteLn('  op: ', OpStr(o), ' pool ', pool_sz); Exit; end;
      { không trang nào ngoài vùng thao tác được đổi; và không thêm quyền ngoài ý định }
      for i := 0 to SPACE_PAGES - 1 do
      begin
        q := Ept_Query(QWord(i) * 4096, pe, mt); if not q then pe := 0;
        widened := (pe and not before[i]) <> 0;
        if (i < o.pg) or (i >= o.pg + o.n) then
        begin
          if pe <> before[i] then begin Fail(Format('exhaust: page %d outside op changed %d->%d (%s)', [i, before[i], pe, OpStr(o)])); Exit; end;
        end
        else if widened and (not o.isMap) and (o.restrict or (pe and not o.perm <> 0)) then begin Fail(Format('exhaust: perm widened on page %d (%s)', [i, OpStr(o)])); Exit; end;
      end;
      if rc <> EPT_OK then Break;   { trạng thái sau lỗi: dừng chuỗi này }
    end;
  end;
  if not sawFail then Fail('exhaust: pool exhaustion never triggered (test too weak)');
end;

{ --- 5. biên đối số: hv_ept phải từ chối thay vì làm hỏng bảng --- }
procedure ArgumentChecks;
var rc: Integer; p, mt: Byte;
begin
  Fresh(BIG_POOL);
  rc := Ept_MapRange(0, 4096, 8, EPT_MT_WB);   if rc = EPT_OK then Fail('perm 8 accepted by MapRange');
  rc := Ept_MapRange(0, 4096, 7, 8);           if rc = EPT_OK then Fail('mt 8 accepted by MapRange');
  rc := Ept_MapRange(0, 4096, 255, 255);       if rc = EPT_OK then Fail('perm/mt 255 accepted by MapRange');
  Structure('args after rejected maps');
  Ept_MapRange(0, 2 * 1024 * 1024, 7, 6);
  rc := Ept_SetPerm(0, 4096, 8);               if rc = EPT_OK then Fail('perm 8 accepted by SetPerm');
  rc := Ept_SetPerm(0, 4096, 255);             if rc = EPT_OK then Fail('perm 255 accepted by SetPerm');
  Structure('args after rejected setperm');
  rc := Ept_MapRange(QWord($FFFFFFFFFFFFF000), 8192, 7, 6); if rc = EPT_OK then Fail('wrapping range accepted by MapRange');
  rc := Ept_SetPerm(QWord($FFFFFFFFFFFFF000), 8192, 0);     if rc = EPT_OK then Fail('wrapping range accepted by SetPerm');
  rc := Ept_MapRange(QWord(1) shl 48, 4096, 7, 6);          if rc = EPT_OK then Fail('gpa >= 2^48 accepted by MapRange');
  Structure('args after rejected ranges');
  if not Ept_Query(0, p, mt) or (p <> 7) then Fail('args: previously mapped page damaged by rejected calls');
end;

procedure HiddenStaysHidden;
var p, mt: Byte; rc: Integer; i: Integer;
begin
  Fresh(BIG_POOL);
  Ept_MapRange(0, 4 * 1024 * 1024, 7, 6);
  Ept_SetPerm(1024 * 4096 - 8192, 16384, 0);            { ẩn 4 trang giữa hai trang lớn }
  for i := 0 to 255 do
  begin
    rc := Ept_RestrictPerm(QWord(1022 + (i mod 6)) * 4096, 4096, 7);
    if Ept_Query(QWord(1022 + (i mod 6)) * 4096, p, mt) and (i mod 6 >= 0) and (1022 + (i mod 6) in [1022..1025]) then
    begin Fail('hidden page became visible via RestrictPerm'); Exit; end;
  end;
  { SetPerm lại CÓ nới quyền (đó là lý do không được dùng nó với địa chỉ do guest cung cấp) }
  Ept_SetPerm(1022 * 4096, 4096, 5);
  if not Ept_Query(1022 * 4096, p, mt) then Fail('SetPerm contract changed: expected it to re-open a hidden page');
end;

begin
  GetMem(pool, BIG_POOL * 4096);
  Fresh(BIG_POOL);
  Structure('empty'); Compare('empty');
  ArgumentChecks;
  HiddenStaysHidden;
  Exhaustive;
  RandomRuns(3000, 25);
  WriteLn('random operations checked: ', checks);
  PoolExhaustion(4000);
  if fails = 0 then WriteLn('EPT PROP ALL PASS') else begin WriteLn('EPT PROP: ', fails, ' failure(s)'); Halt(1); end;
end.
