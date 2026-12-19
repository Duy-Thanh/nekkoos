{
  MODULE: mm_frame - bộ cấp khung vật lý (R1). Đặc tả: docs/design/mm_frame.md
  Buddy theo bậc + bộ đệm khung đơn theo lõi + dự trữ kernel + fail-stop có chẩn đoán.
  Không phụ thuộc phần cứng: chỉ dùng mm_platform.
}
unit mm_frame;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}

interface

const
  MM_OK = 0;
  MM_E_BADADDR = -1;
  MM_E_NOTUSED = -2;
  MM_E_RESERVED = -3;
  MM_E_OVERFLOW = -4;

  MMF_ZERO = 1;       { xoá về 0 }
  MMF_DMA32 = 2;      { buộc địa chỉ < 4 GiB }
  MMF_KERNEL = 4;     { được dùng dự trữ kernel }

  MMK_KERNEL = 1;
  MMK_USER_DATA = 2;
  MMK_USER_CODE = 3;
  MMK_PAGETABLE = 4;
  MMK_DMA = 5;
  MMK_DEVICE = 6;
  MMK_SHARED = 7;

  MMR_USABLE = 1;     { loại vùng trong danh sách truyền cho Init }
  MMR_RESERVED = 2;

  MM_MAX_OWNERS = 256;

{ regions: mảng QWord, mỗi vùng 3 phần tử [base, số trang, loại];
  pinned: mảng QWord, mỗi mục 2 phần tử [pfn đầu, số khung]: giữ RESERVED dù nằm trong vùng USABLE.
  Các vùng không được chồng nhau, trừ vùng RESERVED đè lên USABLE (RESERVED thắng). }
procedure MmFrame_Init(regions: Pointer; count: Cardinal; pinned: Pointer; pinnedCount: Cardinal);
procedure MmFrame_DumpTrace;
function  MmFrame_Alloc(pages: QWord; flags: Cardinal; kind: Byte; owner: Cardinal): QWord;
function  MmFrame_Free(phys: QWord): Integer;
function  MmFrame_Ref(phys: QWord): Integer;
function  MmFrame_Info(phys: QWord; var ref: Cardinal; var kind: Byte; var owner: Cardinal): Integer;
function  MmFrame_IsFree(phys: QWord): Boolean;
function  MmFrame_FreeCount: QWord;
function  MmFrame_TotalCount: QWord;
function  MmFrame_PhysLimit: QWord;      { địa chỉ ngay sau khung RAM cao nhất }
function  MmFrame_OwnedCount(owner: Cardinal): QWord;
function  MmFrame_CheckInvariants: Cardinal;
procedure MmFrame_SetStrict(on: Boolean);
procedure MmFrame_SetDebug(on: Boolean);
function  MmFrame_DebugOn: Boolean;

implementation

uses mm_platform;

const
  PAGE = 4096;
  MAX_ORDER = 18;
  NIL_PFN = $FFFFFFFF;
  ZONE_LIMIT_PFN = $100000;          { 4 GiB }
  MAX_SECTIONS = 128;
  MAX_REGIONS = 512;
  MAX_CORES = 64;
  MAX_CACHE = 64;

  ST_FREE = 0; ST_USED = 1; ST_RESERVED = 2; ST_TRANSIT = 3;
  KIND_CACHED = $80;
  NO_ORDER = $FF;
  POISON = $DE;

  OP_ALLOC = 1; OP_FREE = 2; OP_REF = 3; OP_ERR = 4; OP_RECLAIM = 5;

type
  PFrame = ^TFrame;
  TFrame = packed record
    Ref: Cardinal;
    State, Kind, Order, Zone: Byte;
    Owner: Cardinal;
    Next, Prev: Cardinal;
    Gen: Word;
    Flags: Byte;       { bit 0: đã tô mẫu khi free }
    Pad: Byte;
  end;

  TSection = record
    Base, Count: QWord;   { pfn đầu, số khung }
    Fr: PFrame;
  end;

  TCache = record
    Lock: Cardinal;
    Count: Cardinal;
    Slot: array[0..MAX_CACHE - 1] of Cardinal;
  end;

var
  Sections: array[0..MAX_SECTIONS - 1] of TSection;
  SectionCount: Cardinal = 0;
  Head: array[0..1, 0..MAX_ORDER] of Cardinal;
  BuddyLock: Cardinal = 0;
  FreeTotal: QWord = 0;        { khung trong danh sách buddy }
  CachedTotal: QWord = 0;      { khung trong bộ đệm }
  Total: QWord = 0;
  HighPfn: QWord = 0;
  Reserve: QWord = 0;
  Batch: Cardinal = 2;
  Caches: array[0..MAX_CORES - 1, 0..1] of TCache;
  Owned: array[0..MM_MAX_OWNERS - 1] of QWord;
  Strict: Boolean = True;
  Debug: Boolean = True;
  Ready: Boolean = False;
  LastSec: Cardinal = 0;
  TraceA: array[0..255] of QWord;
  TraceB: array[0..255] of QWord;
  TraceIdx: QWord = 0;

{ ---- chẩn đoán ---- }

procedure Trace(op: Byte; phys: QWord; extra: QWord);
var i: QWord;
begin
  i := MmPlat_AtomicAdd(TraceIdx, 1) and 255;
  TraceA[i] := (QWord(op) shl 56) or (extra and $00FFFFFFFFFFFFFF);
  TraceB[i] := phys;
end;

procedure DumpTrace;
begin MmFrame_DumpTrace; end;

procedure MmFrame_DumpTrace;
var i, n, idx: QWord;
begin
  MmPlat_Log(#10'mm_frame: 256 thao tac gan nhat (cu -> moi)'#10);
  idx := TraceIdx;
  for n := 0 to 255 do
  begin
    i := (idx + n) and 255;
    if TraceA[i] = 0 then Continue;
    MmPlat_Log('  op='); MmPlat_LogHex(TraceA[i] shr 56);
    MmPlat_Log(' phys='); MmPlat_LogHex(TraceB[i]);
    MmPlat_Log(' x='); MmPlat_LogHex(TraceA[i] and $00FFFFFFFFFFFFFF);
    MmPlat_Log(#10);
  end;
end;

procedure Panic(msg: PChar; phys: QWord);
begin
  MmPlat_Log(#10'*** mm_frame PANIC: '); MmPlat_Log(msg);
  MmPlat_Log(' phys='); MmPlat_LogHex(phys); MmPlat_Log(#10);
  DumpTrace;
  MmPlat_Halt;
end;

{ ---- tra khung ---- }

function FrameOf(pfn: QWord): PFrame;
var i, s: Cardinal;
begin
  Result := nil;
  s := LastSec;
  if (s < SectionCount) and (pfn >= Sections[s].Base) and (pfn < Sections[s].Base + Sections[s].Count) then
  begin
    Result := @Sections[s].Fr[pfn - Sections[s].Base]; Exit;
  end;
  for i := 0 to SectionCount - 1 do
    if (pfn >= Sections[i].Base) and (pfn < Sections[i].Base + Sections[i].Count) then
    begin
      LastSec := i;
      Result := @Sections[i].Fr[pfn - Sections[i].Base]; Exit;
    end;
end;

function PfnOf(fr: PFrame): QWord;
var i: Cardinal;
begin
  for i := 0 to SectionCount - 1 do
    if (PtrUInt(fr) >= PtrUInt(Sections[i].Fr)) and
       (PtrUInt(fr) < PtrUInt(Sections[i].Fr) + Sections[i].Count * SizeOf(TFrame)) then
    begin
      Result := Sections[i].Base + (PtrUInt(fr) - PtrUInt(Sections[i].Fr)) div SizeOf(TFrame);
      Exit;
    end;
  Result := QWord(-1);
end;

function ZoneOfPfn(pfn: QWord): Byte;
begin
  if pfn < ZONE_LIMIT_PFN then Result := 0 else Result := 1;
end;

{ ---- danh sách buddy (giữ BuddyLock) ---- }

procedure ListPush(zone, order: Byte; pfn: QWord);
var f, h: PFrame; hp: Cardinal;
begin
  f := FrameOf(pfn);
  hp := Head[zone, order];
  f^.Next := hp; f^.Prev := NIL_PFN;
  if hp <> NIL_PFN then begin h := FrameOf(hp); h^.Prev := Cardinal(pfn); end;
  Head[zone, order] := Cardinal(pfn);
  f^.Order := order;
end;

procedure ListRemove(zone, order: Byte; pfn: QWord);
var f, o: PFrame;
begin
  f := FrameOf(pfn);
  if f^.Prev <> NIL_PFN then begin o := FrameOf(f^.Prev); o^.Next := f^.Next; end
  else Head[zone, order] := f^.Next;
  if f^.Next <> NIL_PFN then begin o := FrameOf(f^.Next); o^.Prev := f^.Prev; end;
  f^.Next := NIL_PFN; f^.Prev := NIL_PFN;
  f^.Order := NO_ORDER;
end;

{ Đưa khối tự do (các khung đã State=FREE) vào danh sách, gộp buddy. }
procedure InsertFree(pfn: QWord; order: Byte);
var b: QWord; fb: PFrame; zone: Byte; added: QWord;
begin
  zone := ZoneOfPfn(pfn);
  added := QWord(1) shl order;
  while order < MAX_ORDER do
  begin
    b := pfn xor (QWord(1) shl order);
    fb := FrameOf(b);
    if (fb = nil) or (fb^.State <> ST_FREE) or (fb^.Order <> order) then Break;
    ListRemove(zone, order, b);
    if b < pfn then pfn := b;
    Inc(order);
  end;
  ListPush(zone, order, pfn);
  FreeTotal := FreeTotal + added;
end;

{ Lấy một khối bậc `order` từ zone, chẻ nếu cần. Trả NIL_PFN nếu không có. Khung vẫn State=FREE. }
function TakeBlock(zone, order: Byte): QWord;
var k: Byte; pfn: QWord; f: PFrame;
begin
  Result := NIL_PFN;
  k := order;
  while (k <= MAX_ORDER) and (Head[zone, k] = NIL_PFN) do Inc(k);
  if k > MAX_ORDER then Exit;
  pfn := Head[zone, k];
  ListRemove(zone, k, pfn);
  while k > order do
  begin
    Dec(k);
    f := FrameOf(pfn + (QWord(1) shl k));
    ListPush(zone, k, pfn + (QWord(1) shl k));
    f^.Order := k;
  end;
  FreeTotal := FreeTotal - (QWord(1) shl order);
  Result := pfn;
end;

{ Trả các khung [pfn, pfn+n) (State=FREE) về danh sách bằng các khối căn lề lớn nhất. }
procedure InsertRun(pfn, n: QWord);
var o: Byte;
begin
  while n > 0 do
  begin
    o := 0;
    while (o < MAX_ORDER) and ((pfn and ((QWord(1) shl (o + 1)) - 1)) = 0) and ((QWord(1) shl (o + 1)) <= n) do Inc(o);
    InsertFree(pfn, o);
    pfn := pfn + (QWord(1) shl o);
    n := n - (QWord(1) shl o);
  end;
end;

{ ---- tô mẫu ---- }

procedure PoisonFrame(pfn: QWord; fr: PFrame);
var p: Pointer;
begin
  p := MmPlat_PhysToVirt(pfn * PAGE);
  if p <> nil then MmPlat_Fill(p, POISON, PAGE);
  fr^.Flags := fr^.Flags or 1;
end;

procedure CheckPoison(pfn: QWord; fr: PFrame);
var p: PByte; i: Cardinal;
begin
  if (fr^.Flags and 1) = 0 then Exit;
  fr^.Flags := fr^.Flags and not 1;
  p := MmPlat_PhysToVirt(pfn * PAGE);
  if p = nil then Exit;
  for i := 0 to PAGE - 1 do
    if p[i] <> POISON then
    begin
      MmPlat_Log('mm_frame: mot khung da free bi ghi vao (offset '); MmPlat_LogHex(i); MmPlat_Log(')'#10);
      if Strict then Panic('use-after-free: frame written while free', pfn * PAGE);
      Exit;
    end;
end;

{ ---- khởi tạo ---- }

procedure MmFrame_Init(regions: Pointer; count: Cardinal; pinned: Pointer; pinnedCount: Cardinal);
var
  r: PQWord; pn: PQWord;
  rs, re: array[0..MAX_REGIONS - 1] of QWord;
  rk: array[0..MAX_REGIONS - 1] of Byte;
  n, i, j: Cardinal;
  s, e, t: QWord;
  k: Byte;
  secStart, secEnd: array[0..MAX_SECTIONS - 1] of QWord;
  secs: Cardinal;
  needPages, bestPages, bestStart, sumFrames, off: QWord;
  fr: PFrame;
  pfn, runStart: QWord;
  c, z: Cardinal;
  o: Byte;
  metaBase: QWord;
begin
  if count > MAX_REGIONS then Panic('too many regions', count);
  r := PQWord(regions);
  n := 0;
  for i := 0 to count - 1 do
  begin
    k := Byte(r[i * 3 + 2]);
    s := r[i * 3] div PAGE; e := (r[i * 3] + r[i * 3 + 1] * PAGE) div PAGE;
    if k = MMR_RESERVED then
    begin
      s := r[i * 3] div PAGE; e := (r[i * 3] + r[i * 3 + 1] * PAGE + PAGE - 1) div PAGE;
    end
    else
    begin
      s := (r[i * 3] + PAGE - 1) div PAGE; e := (r[i * 3] + r[i * 3 + 1] * PAGE) div PAGE;
    end;
    if e <= s then Continue;
    rs[n] := s; re[n] := e; rk[n] := k; Inc(n);
  end;
  if n = 0 then Panic('no memory regions', 0);
  { sắp theo đầu }
  for i := 1 to n - 1 do
  begin
    s := rs[i]; e := re[i]; k := rk[i]; j := i;
    while (j > 0) and (rs[j - 1] > s) do begin rs[j] := rs[j - 1]; re[j] := re[j - 1]; rk[j] := rk[j - 1]; Dec(j); end;
    rs[j] := s; re[j] := e; rk[j] := k;
  end;
  { gộp thành phần }
  secs := 0;
  for i := 0 to n - 1 do
  begin
    if (secs > 0) and (rs[i] <= secEnd[secs - 1]) then
    begin
      if re[i] > secEnd[secs - 1] then secEnd[secs - 1] := re[i];
    end
    else
    begin
      if secs = MAX_SECTIONS then Panic('too many memory sections', secs);
      secStart[secs] := rs[i]; secEnd[secs] := re[i]; Inc(secs);
    end;
  end;
  sumFrames := 0;
  for i := 0 to secs - 1 do sumFrames := sumFrames + (secEnd[i] - secStart[i]);
  needPages := (sumFrames * SizeOf(TFrame) + PAGE - 1) div PAGE;
  { đặt mảng bản ghi ở đầu vùng USABLE lớn nhất }
  bestPages := 0; bestStart := 0;
  for i := 0 to n - 1 do
    if (rk[i] = MMR_USABLE) and (re[i] - rs[i] > bestPages) then begin bestPages := re[i] - rs[i]; bestStart := rs[i]; end;
  if bestPages < needPages then Panic('no region large enough for frame metadata', needPages);
  metaBase := bestStart;
  pn := PQWord(pinned);
  for i := 1 to pinnedCount do
    if (pn[(i - 1) * 2] < metaBase + needPages) and (pn[(i - 1) * 2] + pn[(i - 1) * 2 + 1] > metaBase) then
      Panic('pinned frames overlap the metadata area', pn[(i - 1) * 2]);
  off := 0;
  for i := 0 to secs - 1 do
  begin
    Sections[i].Base := secStart[i];
    Sections[i].Count := secEnd[i] - secStart[i];
    Sections[i].Fr := PFrame(MmPlat_PhysToVirt(metaBase * PAGE + off * SizeOf(TFrame)));
    if Sections[i].Fr = nil then Panic('metadata not addressable', metaBase * PAGE);
    off := off + Sections[i].Count;
  end;
  SectionCount := secs;
  HighPfn := secEnd[secs - 1];
  { đặt trạng thái ban đầu }
  for i := 0 to secs - 1 do
  begin
    MmPlat_Fill(Sections[i].Fr, 0, Sections[i].Count * SizeOf(TFrame));
    for t := 0 to Sections[i].Count - 1 do
    begin
      fr := @Sections[i].Fr[t];
      fr^.State := ST_RESERVED; fr^.Order := NO_ORDER;
      fr^.Next := NIL_PFN; fr^.Prev := NIL_PFN;
      fr^.Zone := ZoneOfPfn(Sections[i].Base + t);
    end;
  end;
  for i := 0 to n - 1 do
    if rk[i] = MMR_USABLE then
      for pfn := rs[i] to re[i] - 1 do FrameOf(pfn)^.State := ST_FREE;
  for i := 0 to n - 1 do
    if rk[i] = MMR_RESERVED then
      for pfn := rs[i] to re[i] - 1 do FrameOf(pfn)^.State := ST_RESERVED;
  for i := 1 to pinnedCount do
    for pfn := pn[(i - 1) * 2] to pn[(i - 1) * 2] + pn[(i - 1) * 2 + 1] - 1 do
    begin
      fr := FrameOf(pfn);
      if fr <> nil then fr^.State := ST_RESERVED;
    end;
  for pfn := metaBase to metaBase + needPages - 1 do FrameOf(pfn)^.State := ST_RESERVED;
  { danh sách tự do }
  for z := 0 to 1 do for o := 0 to MAX_ORDER do Head[z, o] := NIL_PFN;
  FreeTotal := 0; Total := 0;
  for i := 0 to secs - 1 do
  begin
    runStart := QWord(-1);
    for t := 0 to Sections[i].Count do
    begin
      if (t < Sections[i].Count) and (Sections[i].Fr[t].State = ST_FREE) then
      begin
        Inc(Total);
        if runStart = QWord(-1) then runStart := Sections[i].Base + t;
      end
      else if runStart <> QWord(-1) then
      begin
        InsertRun(runStart, Sections[i].Base + t - runStart);
        runStart := QWord(-1);
      end;
    end;
  end;
  { dự trữ kernel }
  Reserve := Total div 100;
  if Reserve < 64 then Reserve := 64;
  if Reserve > 1024 then Reserve := 1024;
  if Reserve > Total div 10 then Reserve := Total div 10;
  Batch := Total div 1024;
  if Batch < 2 then Batch := 2;
  if Batch > 32 then Batch := 32;
  for c := 0 to MAX_CORES - 1 do for z := 0 to 1 do
  begin Caches[c, z].Lock := 0; Caches[c, z].Count := 0; end;
  for c := 0 to MM_MAX_OWNERS - 1 do Owned[c] := 0;
  CachedTotal := 0;
  Ready := True;
end;

{ ---- cấp phát ---- }

procedure Reclaim;
var c, z, j: Cardinal; f: PFrame; pfn: QWord;
begin
  Trace(OP_RECLAIM, 0, 0);
  for c := 0 to MAX_CORES - 1 do for z := 0 to 1 do
    if Caches[c, z].Count > 0 then
    begin
      MmPlat_Lock(Caches[c, z].Lock);
      MmPlat_Lock(BuddyLock);
      for j := 1 to Caches[c, z].Count do
      begin
        pfn := Caches[c, z].Slot[j - 1];
        f := FrameOf(pfn);
        f^.State := ST_FREE; f^.Ref := 0; f^.Kind := 0; f^.Owner := 0;
        InsertFree(pfn, 0);
      end;
      MmPlat_AtomicAdd(CachedTotal, -Int64(Caches[c, z].Count));
      Caches[c, z].Count := 0;
      MmPlat_Unlock(BuddyLock);
      MmPlat_Unlock(Caches[c, z].Lock);
    end;
end;

procedure Claim(pfn: QWord; kind: Byte; owner: Cardinal);
var f: PFrame;
begin
  f := FrameOf(pfn);
  f^.State := ST_USED; f^.Ref := 1; f^.Kind := kind; f^.Owner := owner; Inc(f^.Gen);
end;

{ Lấy `want` khung đơn từ buddy vào bộ đệm, trả một khung cho người gọi (giữ khoá bộ đệm). }
function RefillAndTake(cache: Cardinal; zone: Byte; flags: Cardinal; core: Cardinal): QWord;
var n, k: QWord; pfn: QWord; f: PFrame; avail: QWord;
begin
  Result := NIL_PFN;
  MmPlat_Lock(BuddyLock);
  avail := FreeTotal;
  if (flags and MMF_KERNEL) = 0 then
  begin
    if avail > Reserve then avail := avail - Reserve else avail := 0;
  end;
  n := Batch;
  if n > avail then n := avail;
  if n > 0 then
  begin
    pfn := TakeBlock(zone, 0);
    if pfn <> NIL_PFN then
    begin
      Result := pfn;
      for k := 2 to n do
      begin
        pfn := TakeBlock(zone, 0);
        if pfn = NIL_PFN then Break;
        f := FrameOf(pfn);
        f^.State := ST_USED; f^.Ref := 1; f^.Kind := KIND_CACHED; f^.Owner := 0;
        Caches[core, zone].Slot[Caches[core, zone].Count] := Cardinal(pfn);
        Inc(Caches[core, zone].Count);
        MmPlat_AtomicAdd(CachedTotal, 1);
      end;
    end;
  end;
  MmPlat_Unlock(BuddyLock);
end;

function AllocOneFrame(flags: Cardinal): QWord;
var
  core: Cardinal; zs: array[0..1] of Byte; nz, zi: Cardinal; z: Byte; pfn: QWord; tries: Integer;
begin
  Result := NIL_PFN;
  core := MmPlat_CoreId;
  if (flags and MMF_DMA32) <> 0 then begin zs[0] := 0; nz := 1; end
  else begin zs[0] := 1; zs[1] := 0; nz := 2; end;
  for tries := 0 to 1 do
  begin
    for zi := 0 to nz - 1 do
    begin
      z := zs[zi];
      if core < MAX_CORES then
      begin
        MmPlat_Lock(Caches[core, z].Lock);
        if Caches[core, z].Count > 0 then
        begin
          Dec(Caches[core, z].Count);
          pfn := Caches[core, z].Slot[Caches[core, z].Count];
          MmPlat_AtomicAdd(CachedTotal, -1);
          MmPlat_Unlock(Caches[core, z].Lock);
          Result := pfn; Exit;
        end;
        pfn := RefillAndTake(core, z, flags, core);
        MmPlat_Unlock(Caches[core, z].Lock);
      end
      else
      begin
        MmPlat_Lock(BuddyLock);
        pfn := TakeBlock(z, 0);
        MmPlat_Unlock(BuddyLock);
      end;
      if pfn <> NIL_PFN then begin Result := pfn; Exit; end;
    end;
    if tries = 0 then Reclaim;
  end;
end;

function MmFrame_Alloc(pages: QWord; flags: Cardinal; kind: Byte; owner: Cardinal): QWord;
var
  irq: QWord; order: Byte; pfn, i: QWord; zs: array[0..1] of Byte; nz, zi: Cardinal;
  f: PFrame; tries: Integer; tail: QWord;
begin
  Result := 0;
  if (not Ready) or (pages = 0) then Exit;
  order := 0;
  while (QWord(1) shl order) < pages do
  begin
    Inc(order);
    if order > MAX_ORDER then Exit;
  end;
  irq := MmPlat_IrqSave;
  pfn := NIL_PFN;
  if pages = 1 then
  begin
    pfn := AllocOneFrame(flags);
    if pfn <> NIL_PFN then
    begin
      f := FrameOf(pfn);
      CheckPoison(pfn, f);
      f^.State := ST_USED; f^.Ref := 1; f^.Kind := kind; f^.Owner := owner; Inc(f^.Gen);
    end;
  end
  else
  begin
    if (flags and MMF_DMA32) <> 0 then begin zs[0] := 0; nz := 1; end
    else begin zs[0] := 1; zs[1] := 0; nz := 2; end;
    for tries := 0 to 1 do
    begin
      MmPlat_Lock(BuddyLock);
      if ((flags and MMF_KERNEL) <> 0) or (FreeTotal >= pages + Reserve) then
        for zi := 0 to nz - 1 do
        begin
          pfn := TakeBlock(zs[zi], order);
          if pfn <> NIL_PFN then Break;
        end;
      if pfn <> NIL_PFN then
      begin
        tail := (QWord(1) shl order) - pages;
        if tail > 0 then
          for i := pages to (QWord(1) shl order) - 1 do FrameOf(pfn + i)^.Order := NO_ORDER;
        for i := 0 to pages - 1 do Claim(pfn + i, kind, owner);
        if tail > 0 then InsertRun(pfn + pages, tail);
      end;
      MmPlat_Unlock(BuddyLock);
      if (pfn <> NIL_PFN) or (tries = 1) then Break;
      Reclaim;
    end;
    if pfn <> NIL_PFN then
      for i := 0 to pages - 1 do CheckPoison(pfn + i, FrameOf(pfn + i));
  end;
  MmPlat_IrqRestore(irq);
  if pfn = NIL_PFN then begin Trace(OP_ERR, 0, pages); Exit; end;
  if (kind <> 0) or True then
    if owner < MM_MAX_OWNERS then MmPlat_AtomicAdd(Owned[owner], pages);
  if (flags and MMF_ZERO) <> 0 then MmPlat_Fill(MmPlat_PhysToVirt(pfn * PAGE), 0, pages * PAGE);
  Trace(OP_ALLOC, pfn * PAGE, pages);
  Result := pfn * PAGE;
end;

{ ---- free / ref ---- }

function Fail(code: Integer; msg: PChar; phys: QWord): Integer;
begin
  Trace(OP_ERR, phys, QWord(-code));
  if Strict then Panic(msg, phys);
  Result := code;
end;

function MmFrame_Ref(phys: QWord): Integer;
var irq: QWord; f: PFrame; code: Integer;
begin
  if (phys and (PAGE - 1)) <> 0 then begin Result := Fail(MM_E_BADADDR, 'Ref: unaligned address', phys); Exit; end;
  f := FrameOf(phys div PAGE);
  if f = nil then begin Result := Fail(MM_E_BADADDR, 'Ref: address outside RAM', phys); Exit; end;
  irq := MmPlat_IrqSave;
  MmPlat_Lock(BuddyLock);
  code := MM_OK;
  if f^.State = ST_RESERVED then code := MM_E_RESERVED
  else if (f^.State <> ST_USED) or (f^.Kind = KIND_CACHED) then code := MM_E_NOTUSED
  else if f^.Ref = $FFFFFFFF then code := MM_E_OVERFLOW
  else Inc(f^.Ref);
  MmPlat_Unlock(BuddyLock);
  MmPlat_IrqRestore(irq);
  if code <> MM_OK then begin Result := Fail(code, 'Ref: invalid frame', phys); Exit; end;
  Trace(OP_REF, phys, 0);
  Result := MM_OK;
end;

function MmFrame_Free(phys: QWord): Integer;
var
  irq: QWord; f: PFrame; code: Integer; pfn: QWord; owner: Cardinal; last: Boolean;
  core: Cardinal; z: Byte; half, j: Cardinal; q: PFrame; p: QWord;
begin
  if (phys and (PAGE - 1)) <> 0 then begin Result := Fail(MM_E_BADADDR, 'Free: unaligned address', phys); Exit; end;
  pfn := phys div PAGE;
  f := FrameOf(pfn);
  if f = nil then begin Result := Fail(MM_E_BADADDR, 'Free: address outside RAM', phys); Exit; end;
  irq := MmPlat_IrqSave;
  MmPlat_Lock(BuddyLock);
  code := MM_OK; last := False; owner := 0;
  if f^.State = ST_RESERVED then code := MM_E_RESERVED
  else if (f^.State <> ST_USED) or (f^.Kind = KIND_CACHED) then code := MM_E_NOTUSED
  else if f^.Ref > 1 then Dec(f^.Ref)
  else
  begin
    last := True; owner := f^.Owner;
    f^.Ref := 0; f^.State := ST_TRANSIT;
  end;
  MmPlat_Unlock(BuddyLock);
  if code <> MM_OK then
  begin
    MmPlat_IrqRestore(irq);
    Result := Fail(code, 'Free: invalid frame', phys); Exit;
  end;
  Trace(OP_FREE, phys, Ord(last));
  if last then
  begin
    if owner < MM_MAX_OWNERS then MmPlat_AtomicAdd(Owned[owner], -1);
    if Debug then PoisonFrame(pfn, f);
    f^.Kind := 0; f^.Owner := 0;
    core := MmPlat_CoreId; z := f^.Zone;
    if core < MAX_CORES then
    begin
      MmPlat_Lock(Caches[core, z].Lock);
      if Caches[core, z].Count >= Batch * 2 then
      begin
        { đổ nửa bộ đệm về buddy }
        half := Caches[core, z].Count div 2;
        MmPlat_Lock(BuddyLock);
        for j := Caches[core, z].Count - half to Caches[core, z].Count - 1 do
        begin
          p := Caches[core, z].Slot[j];
          q := FrameOf(p);
          q^.State := ST_FREE; q^.Ref := 0; q^.Kind := 0; q^.Owner := 0;
          InsertFree(p, 0);
        end;
        Caches[core, z].Count := Caches[core, z].Count - half;
        MmPlat_AtomicAdd(CachedTotal, -Int64(half));
        MmPlat_Unlock(BuddyLock);
      end;
      f^.State := ST_USED; f^.Ref := 1; f^.Kind := KIND_CACHED;
      Caches[core, z].Slot[Caches[core, z].Count] := Cardinal(pfn);
      Inc(Caches[core, z].Count);
      MmPlat_AtomicAdd(CachedTotal, 1);
      MmPlat_Unlock(Caches[core, z].Lock);
    end
    else
    begin
      MmPlat_Lock(BuddyLock);
      f^.State := ST_FREE;
      InsertFree(pfn, 0);
      MmPlat_Unlock(BuddyLock);
    end;
  end;
  MmPlat_IrqRestore(irq);
  Result := MM_OK;
end;

function MmFrame_Info(phys: QWord; var ref: Cardinal; var kind: Byte; var owner: Cardinal): Integer;
var irq: QWord; f: PFrame;
begin
  ref := 0; kind := 0; owner := 0;
  if (phys and (PAGE - 1)) <> 0 then begin Result := MM_E_BADADDR; Exit; end;
  f := FrameOf(phys div PAGE);
  if f = nil then begin Result := MM_E_BADADDR; Exit; end;
  irq := MmPlat_IrqSave;
  MmPlat_Lock(BuddyLock);
  if f^.State = ST_RESERVED then Result := MM_E_RESERVED
  else if (f^.State <> ST_USED) or (f^.Kind = KIND_CACHED) then Result := MM_E_NOTUSED
  else begin ref := f^.Ref; kind := f^.Kind; owner := f^.Owner; Result := MM_OK; end;
  MmPlat_Unlock(BuddyLock);
  MmPlat_IrqRestore(irq);
end;

function MmFrame_IsFree(phys: QWord): Boolean;
var f: PFrame;
begin
  f := FrameOf(phys div PAGE);
  Result := (f <> nil) and ((f^.State = ST_FREE) or (f^.State = ST_TRANSIT) or ((f^.State = ST_USED) and (f^.Kind = KIND_CACHED)));
end;

function MmFrame_FreeCount: QWord; begin Result := FreeTotal + CachedTotal; end;
function MmFrame_TotalCount: QWord; begin Result := Total; end;
function MmFrame_PhysLimit: QWord; begin Result := HighPfn * PAGE; end;
function MmFrame_OwnedCount(owner: Cardinal): QWord;
begin
  if owner < MM_MAX_OWNERS then Result := Owned[owner] else Result := 0;
end;
procedure MmFrame_SetStrict(on: Boolean); begin Strict := on; end;
procedure MmFrame_SetDebug(on: Boolean); begin Debug := on; end;
function MmFrame_DebugOn: Boolean; begin Result := Debug; end;

{ ---- kiểm bất biến (chỉ gọi khi yên tĩnh) ---- }

function MmFrame_CheckInvariants: Cardinal;
var
  nbad: Cardinal; z, o: Byte; pfn: QWord; f, fb: PFrame; nxt, prv: Cardinal;
  listed, freeScan, cachedScan, cachedList, k, b: QWord; i, c, zz, j: Cardinal;

  procedure Bad(msg: PChar; at: QWord);
  begin
    Inc(nbad);
    MmPlat_Log('INVARIANT: '); MmPlat_Log(msg); MmPlat_Log(' @'); MmPlat_LogHex(at); MmPlat_Log(#10);
  end;
begin
  nbad := 0; listed := 0; freeScan := 0; cachedScan := 0; cachedList := 0;
  for z := 0 to 1 do for o := 0 to MAX_ORDER do
  begin
    nxt := Head[z, o]; prv := NIL_PFN;
    while nxt <> NIL_PFN do
    begin
      f := FrameOf(nxt);
      if f = nil then begin Bad('list node outside RAM', nxt); Break; end;
      if f^.State <> ST_FREE then Bad('list node not FREE', nxt);
      if f^.Order <> o then Bad('list node wrong order', nxt);
      if f^.Prev <> prv then Bad('list prev link', nxt);
      if f^.Ref <> 0 then Bad('free frame with Ref', nxt);
      if (nxt and ((QWord(1) shl o) - 1)) <> 0 then Bad('block misaligned', nxt);
      if f^.Zone <> z then Bad('block in wrong zone', nxt);
      for k := 1 to (QWord(1) shl o) - 1 do
      begin
        fb := FrameOf(nxt + k);
        if (fb = nil) or (fb^.State <> ST_FREE) or (fb^.Order <> NO_ORDER) or (fb^.Zone <> z) then
        begin Bad('block tail frame', nxt + k); Break; end;
      end;
      if o < MAX_ORDER then
      begin
        b := QWord(nxt) xor (QWord(1) shl o);
        fb := FrameOf(b);
        if (fb <> nil) and (fb^.State = ST_FREE) and (fb^.Order = o) then Bad('unmerged buddies', nxt);
      end;
      listed := listed + (QWord(1) shl o);
      prv := nxt; nxt := f^.Next;
    end;
  end;
  for i := 0 to SectionCount - 1 do
    for pfn := 0 to Sections[i].Count - 1 do
    begin
      f := @Sections[i].Fr[pfn];
      case f^.State of
        ST_FREE: begin Inc(freeScan); if f^.Ref <> 0 then Bad('FREE with Ref', Sections[i].Base + pfn); end;
        ST_USED:
          begin
            if f^.Ref = 0 then Bad('USED with Ref 0', Sections[i].Base + pfn);
            if f^.Kind = KIND_CACHED then Inc(cachedScan);
          end;
        ST_TRANSIT: Bad('frame stuck in TRANSIT', Sections[i].Base + pfn);
      end;
    end;
  for c := 0 to MAX_CORES - 1 do for zz := 0 to 1 do
    for j := 1 to Caches[c, zz].Count do
    begin
      Inc(cachedList);
      f := FrameOf(Caches[c, zz].Slot[j - 1]);
      if (f = nil) or (f^.State <> ST_USED) or (f^.Kind <> KIND_CACHED) then Bad('cache slot not CACHED', Caches[c, zz].Slot[j - 1]);
    end;
  if listed <> FreeTotal then Bad('FreeTotal != listed', listed);
  if freeScan <> listed then Bad('FREE frames != listed', freeScan);
  if cachedScan <> cachedList then Bad('cached scan != cache slots', cachedScan);
  if cachedList <> CachedTotal then Bad('CachedTotal wrong', cachedList);
  Result := nbad;
end;

end.
