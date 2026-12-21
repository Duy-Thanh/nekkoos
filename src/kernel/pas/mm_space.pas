{
  MODULE: mm_space - không gian địa chỉ (R2). Đặc tả: docs/design/mm_space.md
  Lõi thuần: danh sách vùng (VMA) + bảng trang qua giao diện mm_arch, quyền suy ra từ loại vùng (W^X),
  user-copy qua VMA, hạn mức khung. Chưa nối vào kernel (bước 1 của §8).
  Header + mảng VMA nằm trong 2 khung liền nhau từ mm_frame (Q2); không dùng heap.
}
unit mm_space;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}

interface

const
  SP_OK = 0;
  SP_E_NOMEM = -1;      { hết khung }
  SP_E_LIMIT = -2;      { vượt hạn mức khung hoặc số VMA }
  SP_E_RANGE = -3;      { đối số/khoảng địa chỉ không hợp lệ }
  SP_E_OVERLAP = -4;    { chỗ đã có vùng khác }
  SP_E_KIND = -5;       { loại vùng không hợp lệ cho thao tác }
  SP_E_DYING = -6;
  SP_E_FAULT = -7;      { địa chỉ user không map / không có quyền }
  SP_E_BADSPACE = -8;
  SP_E_BUSY = -9;       { còn lõi đang chạy không gian này }

  VMA_CODE = 0; VMA_RODATA = 1; VMA_DATA = 2; VMA_STACK = 3; VMA_HEAP = 4;
  VMA_SHARED = 5; VMA_MMIO = 6; VMA_DMA = 7; VMA_GUARD = 8;

  SP_MAX_VMAS = 512;
  SP_MAX_CALL_PAGES = 16384;
  SP_MAX_COPY = 65536;

{ Kiểm tràn duy nhất: [va, va+len) nằm trong vùng user, không quấn vòng. }
function  SpaceRangeOk(va, len: QWord): Boolean;
function  SpacePagesOk(va, pages: QWord): Boolean;      { va căn trang, 1 <= pages <= SP_MAX_CALL_PAGES }
function  SpaceKindPerm(kind: Byte): Cardinal;          { bit PERM_*; 0 nếu GUARD hoặc loại sai }

function  Space_Create(owner: Cardinal; limit: QWord; var sp: Pointer): Integer;
function  Space_Destroy(sp: Pointer): Integer;
function  Space_MapAnon(sp: Pointer; hint, pages: QWord; kind: Byte; tag: Cardinal; var va: QWord): Integer;
function  Space_MapPhys(sp: Pointer; hint, phys, pages: QWord; kind: Byte; var va: QWord): Integer;
function  Space_MapShared(sp, src: Pointer; srcVa, pages, hint: QWord; var va: QWord): Integer;
function  Space_MapFixed(sp: Pointer; va, pages: QWord; kind: Byte; frames: PQWord): Integer;
function  Space_Unmap(sp: Pointer; va, pages: QWord): Integer;
{ Như Space_Unmap; freed = số khung đã trả về mm_frame (khung mượn như MMIO không tính). }
function  Space_UnmapEx(sp: Pointer; va, pages: QWord; var freed: QWord): Integer;
function  Space_Protect(sp: Pointer; va, pages: QWord; kind: Byte): Integer;
function  Space_CopyFromUser(sp: Pointer; dst: Pointer; src, len: QWord): Integer;
function  Space_CopyToUser(sp: Pointer; dst: QWord; src: Pointer; len: QWord): Integer;
{ [va, va+len) đọc (hoặc ghi) được trọn vẹn? SP_OK, SP_E_RANGE hoặc SP_E_FAULT. Không chép gì. }
function  Space_Accessible(sp: Pointer; va, len: QWord; write: Boolean): Integer;
function  Space_UserStringLen(sp: Pointer; src, maxLen: QWord; var len: QWord): Integer;
{ Nạp ảnh chương trình: ánh xạ `pages` trang từ va (căn trang) với quyền theo kind (CODE/RODATA/DATA), khung zero,
  rồi chép dataLen byte từ data vào va+skip. Tất cả hoặc không gì cả; việc chép xong trước khi tiến trình chạy. }
function  Space_MapImage(sp: Pointer; va, pages: QWord; kind: Byte; skip: QWord; data: PByte; dataLen: QWord): Integer;
{ Cầu nối trong lúc bộ nhớ chuyển dần sang mm_space: thread vẫn giữ gốc bảng trang (root) làm tay cầm. }
function  Space_Root(sp: Pointer): QWord;
function  Space_FromRoot(root: QWord): Pointer;       { nil nếu gốc này không do mm_space tạo }
{ Bỏ phần quản lý (header, sổ đăng ký) nhưng KHÔNG đụng bảng trang và khung lá: người gọi huỷ gốc bằng đường cũ. }
function  Space_Release(sp: Pointer): Integer;
function  Space_Activate(sp: Pointer): Integer;
procedure Space_Deactivate(sp: Pointer);
function  Space_Resolve(sp: Pointer; va: QWord; var phys: QWord; var kind: Byte): Integer;
function  Space_FramesUsed(sp: Pointer): QWord;
function  Space_VmaCount(sp: Pointer): Cardinal;
function  Space_CheckInvariants(sp: Pointer): Cardinal;
{ Chế độ gỡ lỗi (SPACE_DEBUG): sau mỗi thao tác bộ nhớ của tiến trình, kiểm bất biến S1-S8 của không gian đó và
  in `SPACE INVARIANT: ...` ra serial nếu có vi phạm (không dừng máy). Space_Violations cộng dồn. Mặc định BẬT. }
procedure Space_SetDebug(on: Boolean);
function  Space_DebugOn: Boolean;
procedure Space_DebugCheck(sp: Pointer; what: PChar);
function  Space_Violations: QWord;
{ Tự kiểm khi boot trên bảng trang thật: 0 = đạt, khác 0 = số hiệu bước hỏng. Không để lại khung nào. }
function  Space_SelfTest: Integer;

implementation

uses mm_platform, mm_frame, mm_arch;

const
  MAGIC = $5350414D;
  HDR_PAGES = 4;       { 256 byte header + 512 VMA x 24 byte = 12544 byte }
  VMA_OFF = 256;
  ST_ALIVE = 1; ST_DYING = 2;
  REG_MAX = 512;
  SRC_ANON = 0;     { khung mới, zero }
  SRC_ADOPT = 1;    { mảng khung do người gọi cấp, Space nhận sở hữu }
  SRC_CONTIG = 2;   { khung liên tiếp do người gọi cấp, Space nhận sở hữu (DMA) }
  SRC_BORROW = 3;   { khung không thuộc mm_frame (MMIO): không sở hữu }
  SRC_REF = 4;      { thêm một chủ cho khung của Space khác }

type
  PVma = ^TVma;
  TVma = packed record Lo, Hi: QWord; Tag: Cardinal; Kind: Byte; Owned: Byte; Pad: Word; end;
  PHdr = ^THdr;
  THdr = record
    Magic, State, Lock, NV: Cardinal;
    Root, SelfPhys, Limit, DataPages, CoreMask, TablePages: QWord;
    Owner: Cardinal;
  end;

var
  Reg: array[0..REG_MAX - 1] of PHdr;
  RegLock: Cardinal = 0;

function RegAdd(h: PHdr): Boolean;
var i: Integer;
begin
  Result := False;
  MmPlat_Lock(RegLock);
  for i := 0 to REG_MAX - 1 do if Reg[i] = nil then begin Reg[i] := h; Result := True; Break; end;
  MmPlat_Unlock(RegLock);
end;

procedure RegRemove(h: PHdr);
var i: Integer;
begin
  MmPlat_Lock(RegLock);
  for i := 0 to REG_MAX - 1 do if Reg[i] = h then Reg[i] := nil;
  MmPlat_Unlock(RegLock);
end;

function V(h: PHdr; i: Integer): PVma;
begin Result := PVma(PByte(h) + VMA_OFF + QWord(i) * SizeOf(TVma)); end;

function SpaceRangeOk(va, len: QWord): Boolean;
var top: QWord;
begin
  top := MmArch_UserTop;
  Result := (va >= MmArch_UserBottom) and (va <= top) and (len <= top - va);
end;

function SpacePagesOk(va, pages: QWord): Boolean;
begin
  Result := ((va and 4095) = 0) and (pages >= 1) and (pages <= SP_MAX_CALL_PAGES) and SpaceRangeOk(va, pages shl 12);
end;

function SpaceKindPerm(kind: Byte): Cardinal;
begin
  case kind of
    VMA_CODE: Result := PERM_R or PERM_X or PERM_U;
    VMA_RODATA: Result := PERM_R or PERM_U;
    VMA_DATA, VMA_STACK, VMA_HEAP, VMA_SHARED, VMA_MMIO, VMA_DMA: Result := PERM_R or PERM_W or PERM_U;
  else Result := 0;
  end;
end;

function Family(kind: Byte): Integer;
begin
  case kind of
    VMA_CODE, VMA_RODATA: Result := 1;
    VMA_DATA, VMA_STACK, VMA_HEAP: Result := 2;
    VMA_SHARED: Result := 3;
    VMA_MMIO: Result := 4;
    VMA_DMA: Result := 5;
    VMA_GUARD: Result := 6;
  else Result := -1;
  end;
end;

function Used(h: PHdr): QWord;
begin Result := h^.DataPages + HDR_PAGES + 1 + h^.TablePages; end;   { 1 = khung gốc }

procedure FreeHdr(f: QWord);
var i: Integer;
begin for i := 0 to HDR_PAGES - 1 do MmFrame_Free(f + QWord(i) * 4096); end;

procedure CopyBytes(dst, src: PByte; n: QWord);
var i: QWord;
begin i := 0; while i < n do begin dst[i] := src[i]; Inc(i); end; end;

function GetHdr(sp: Pointer): PHdr;
begin
  Result := PHdr(sp);
  if (sp <> nil) and (Result^.Magic <> MAGIC) then Result := nil;
end;

{ Chỉ số VMA đầu tiên có Hi > va (nhị phân); = NV nếu không có. }
function LowerBound(h: PHdr; va: QWord): Integer;
var lo, hi, m: Integer;
begin
  lo := 0; hi := Integer(h^.NV);
  while lo < hi do begin
    m := (lo + hi) shr 1;
    if V(h, m)^.Hi <= va then lo := m + 1 else hi := m;
  end;
  Result := lo;
end;

function RangeFree(h: PHdr; va, len: QWord): Boolean;
var i: Integer;
begin
  i := LowerBound(h, va);
  Result := (i >= Integer(h^.NV)) or (V(h, i)^.Lo >= va + len);
end;

procedure InsertAt(h: PHdr; i: Integer; const x: TVma);
var k: Integer;
begin
  k := Integer(h^.NV);
  while k > i do begin V(h, k)^ := V(h, k - 1)^; Dec(k); end;
  V(h, i)^ := x; Inc(h^.NV);
end;

procedure RemoveAt(h: PHdr; i: Integer);
var k: Integer;
begin
  k := i;
  while k < Integer(h^.NV) - 1 do begin V(h, k)^ := V(h, k + 1)^; Inc(k); end;
  Dec(h^.NV);
end;

{ x nằm chặt bên trong một VMA (Lo < x < Hi)? }
function Cuts(h: PHdr; x: QWord): Boolean;
var i: Integer;
begin
  i := LowerBound(h, x);
  Result := (i < Integer(h^.NV)) and (V(h, i)^.Lo < x);
end;

{ Cắt VMA chứa x chặt thành hai. Người gọi đã kiểm còn chỗ. }
procedure SplitAt(h: PHdr; x: QWord);
var i: Integer; n: TVma;
begin
  i := LowerBound(h, x);
  if (i < Integer(h^.NV)) and (V(h, i)^.Lo < x) then begin
    n := V(h, i)^; n.Lo := x;
    V(h, i)^.Hi := x;
    InsertAt(h, i + 1, n);
  end;
end;

{ hint <> 0: đúng hint; hint = 0: first-fit từ đáy vùng user. }
function Place(h: PHdr; hint, len: QWord; var at: QWord): Integer;
var cand: QWord; i: Integer;
begin
  if hint <> 0 then begin
    if ((hint and 4095) <> 0) or not SpaceRangeOk(hint, len) then begin Result := SP_E_RANGE; Exit; end;
    if not RangeFree(h, hint, len) then begin Result := SP_E_OVERLAP; Exit; end;
    at := hint; Result := SP_OK; Exit;
  end;
  cand := MmArch_UserBottom;
  i := 0;
  while i < Integer(h^.NV) do begin
    if (V(h, i)^.Lo >= cand) and (V(h, i)^.Lo - cand >= len) then Break;
    if V(h, i)^.Hi > cand then cand := V(h, i)^.Hi;
    Inc(i);
  end;
  if not SpaceRangeOk(cand, len) then begin Result := SP_E_NOMEM; Exit; end;
  at := cand; Result := SP_OK;
end;

{ Gỡ n trang đã map từ va. own: đã tính vào DataPages; drop: trả khung về mm_frame. }
procedure UndoPages(h: PHdr; va, n: QWord; own, drop: Boolean);
var i, p: QWord;
begin
  i := 0;
  while i < n do begin
    p := MmArch_ClearLeaf(h^.Root, va + i * 4096);
    MmArch_FlushLocal(va + i * 4096);
    if own and (p <> 0) then Dec(h^.DataPages);
    if drop and (p <> 0) then MmFrame_Free(p);
    Inc(i);
  end;
end;

{ Lõi chung của mọi đường map: tất cả hoặc không gì cả. src = Space nguồn (SRC_REF). }
function MapCore(h: PHdr; va, pages: QWord; kind: Byte; tag: Cardinal; mode: Integer; arr: PQWord; base: QWord; src: PHdr): Integer;
var i, f: QWord; perm: Cardinal; r: Integer; nt: Cardinal; x: TVma; own, drop: Boolean; mk: Byte; sperm: Cardinal;
begin
  perm := SpaceKindPerm(kind);
  own := (mode <> SRC_BORROW) and (kind <> VMA_GUARD);
  drop := (mode = SRC_ANON) or (mode = SRC_REF);
  if kind <> VMA_GUARD then begin
    i := 0;
    while i < pages do begin
      f := 0;
      case mode of
        SRC_ANON: begin
          if kind = VMA_CODE then mk := MMK_USER_CODE else mk := MMK_USER_DATA;
          f := MmFrame_Alloc(1, MMF_ZERO, mk, h^.Owner);
          if f = 0 then begin UndoPages(h, va, i, own, drop); Result := SP_E_NOMEM; Exit; end;
        end;
        SRC_ADOPT: f := arr[i];
        SRC_CONTIG, SRC_BORROW: f := base + i * 4096;
        SRC_REF: begin
          if not MmArch_GetLeaf(src^.Root, base + i * 4096, f, sperm) or (MmFrame_Ref(f) <> MM_OK) then begin
            UndoPages(h, va, i, own, drop); Result := SP_E_FAULT; Exit;
          end;
        end;
      end;
      nt := 0;
      r := MmArch_SetLeaf(h^.Root, va + i * 4096, f, perm, nt);
      h^.TablePages := h^.TablePages + nt;
      if r <> ARCH_OK then begin
        if drop then MmFrame_Free(f);
        UndoPages(h, va, i, own, drop);
        if r = ARCH_E_NOMEM then Result := SP_E_NOMEM else if r = ARCH_E_PERM then Result := SP_E_KIND else Result := SP_E_RANGE;
        Exit;
      end;
      if own then Inc(h^.DataPages);
      if Used(h) > h^.Limit then begin
        UndoPages(h, va, i + 1, own, drop);
        Result := SP_E_LIMIT; Exit;
      end;
      Inc(i);
    end;
  end;
  x.Lo := va; x.Hi := va + pages * 4096; x.Tag := tag; x.Kind := kind; x.Pad := 0;
  if own then x.Owned := 1 else x.Owned := 0;
  InsertAt(h, LowerBound(h, va), x);
  Result := SP_OK;
end;

function Space_Create(owner: Cardinal; limit: QWord; var sp: Pointer): Integer;
var f, root: QWord; h: PHdr; r: Integer;
begin
  sp := nil;
  f := MmFrame_Alloc(HDR_PAGES, MMF_ZERO or MMF_KERNEL, MMK_KERNEL, owner);
  if f = 0 then begin Result := SP_E_NOMEM; Exit; end;
  r := MmArch_NewRoot(owner, root);
  if r <> ARCH_OK then begin FreeHdr(f); Result := SP_E_NOMEM; Exit; end;
  h := PHdr(MmArch_FrameVirt(f));
  h^.Magic := MAGIC; h^.State := ST_ALIVE; h^.Lock := 0; h^.NV := 0;
  h^.Root := root; h^.SelfPhys := f; h^.Limit := limit; h^.DataPages := 0; h^.CoreMask := 0; h^.TablePages := 0; h^.Owner := owner;
  if Used(h) > limit then begin
    h^.Magic := 0; MmArch_FreeRoot(root); FreeHdr(f);
    Result := SP_E_LIMIT; Exit;
  end;
  if not RegAdd(h) then begin
    h^.Magic := 0; MmArch_FreeRoot(root); FreeHdr(f);
    Result := SP_E_NOMEM; Exit;
  end;
  sp := h; Result := SP_OK;
end;

function Space_Destroy(sp: Pointer): Integer;
var h: PHdr; i: Integer; j, n, p, f: QWord; x: PVma;
begin
  h := GetHdr(sp);
  if h = nil then begin Result := SP_E_BADSPACE; Exit; end;
  MmPlat_Lock(h^.Lock);
  if h^.CoreMask <> 0 then begin MmPlat_Unlock(h^.Lock); Result := SP_E_BUSY; Exit; end;
  h^.State := ST_DYING;
  for i := 0 to Integer(h^.NV) - 1 do begin
    x := V(h, i);
    if x^.Kind = VMA_GUARD then Continue;
    n := (x^.Hi - x^.Lo) shr 12; j := 0;
    while j < n do begin
      p := MmArch_ClearLeaf(h^.Root, x^.Lo + j * 4096);
      if (x^.Owned <> 0) and (p <> 0) then MmFrame_Free(p);
      Inc(j);
    end;
  end;
  MmArch_FreeRoot(h^.Root);
  RegRemove(h);
  f := h^.SelfPhys; h^.Magic := 0;
  MmPlat_Unlock(h^.Lock);
  FreeHdr(f);
  Result := SP_OK;
end;

{ Lấy khoá và kiểm trạng thái; cho mọi thao tác đổi VMA. }
function Enter(sp: Pointer; var h: PHdr): Integer;
begin
  h := GetHdr(sp);
  if h = nil then begin Result := SP_E_BADSPACE; Exit; end;
  MmPlat_Lock(h^.Lock);
  if h^.State <> ST_ALIVE then begin MmPlat_Unlock(h^.Lock); Result := SP_E_DYING; Exit; end;
  Result := SP_OK;
end;

function Space_MapAnon(sp: Pointer; hint, pages: QWord; kind: Byte; tag: Cardinal; var va: QWord): Integer;
var h: PHdr; at: QWord; r: Integer;
begin
  va := 0;
  if (kind > VMA_GUARD) or (kind = VMA_SHARED) or (kind = VMA_MMIO) or (kind = VMA_DMA) then begin Result := SP_E_KIND; Exit; end;
  if (pages < 1) or (pages > SP_MAX_CALL_PAGES) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  if h^.NV >= SP_MAX_VMAS then r := SP_E_LIMIT
  else begin
    r := Place(h, hint, pages shl 12, at);
    if r = SP_OK then begin r := MapCore(h, at, pages, kind, tag, SRC_ANON, nil, 0, nil); if r = SP_OK then va := at; end;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

function Space_MapPhys(sp: Pointer; hint, phys, pages: QWord; kind: Byte; var va: QWord): Integer;
var h: PHdr; at, i: QWord; r: Integer; rf: Cardinal; k: Byte; o: Cardinal; mode: Integer;
begin
  va := 0;
  if (kind <> VMA_MMIO) and (kind <> VMA_DMA) then begin Result := SP_E_KIND; Exit; end;
  if ((phys and 4095) <> 0) or (pages < 1) or (pages > SP_MAX_CALL_PAGES) or (phys + (pages shl 12) < phys) then begin Result := SP_E_RANGE; Exit; end;
  { MMIO không được trỏ vào RAM do mm_frame quản (đó là việc của MapShared/MapFixed); DMA phải là khung đang dùng. }
  i := 0;
  while i < pages do begin
    r := MmFrame_Info(phys + i * 4096, rf, k, o);
    if (kind = VMA_MMIO) and ((r = MM_OK) or (r = MM_E_NOTUSED)) then begin Result := SP_E_KIND; Exit; end;
    if (kind = VMA_DMA) and ((r <> MM_OK) or (rf < 1)) then begin Result := SP_E_KIND; Exit; end;
    Inc(i);
  end;
  if kind = VMA_DMA then mode := SRC_CONTIG else mode := SRC_BORROW;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  if h^.NV >= SP_MAX_VMAS then r := SP_E_LIMIT
  else begin
    r := Place(h, hint, pages shl 12, at);
    if r = SP_OK then begin r := MapCore(h, at, pages, kind, 0, mode, nil, phys, nil); if r = SP_OK then va := at; end;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

{ [va, va+len) phải được phủ liên tục bởi VMA mà allow(kind) đúng. Gọi khi đang giữ khoá. }
function Covered(h: PHdr; va, len: QWord; mask: Cardinal): Boolean;
var i: Integer; p, e: QWord;
begin
  Result := False; p := va; e := va + len;
  i := LowerBound(h, p);
  while p < e do begin
    if (i >= Integer(h^.NV)) or (V(h, i)^.Lo > p) then Exit;
    if (mask and (Cardinal(1) shl V(h, i)^.Kind)) = 0 then Exit;
    p := V(h, i)^.Hi; Inc(i);
  end;
  Result := True;
end;

const
  M_SHAREABLE = (1 shl VMA_DATA) or (1 shl VMA_STACK) or (1 shl VMA_HEAP) or (1 shl VMA_SHARED) or (1 shl VMA_DMA);
  M_ALL_BUT_GUARD = $FF;     { kinds 0..7 }

function Space_MapShared(sp, src: Pointer; srcVa, pages, hint: QWord; var va: QWord): Integer;
var h, s: PHdr; at: QWord; r: Integer; a, b: PHdr;
begin
  va := 0;
  h := GetHdr(sp); s := GetHdr(src);
  if (h = nil) or (s = nil) then begin Result := SP_E_BADSPACE; Exit; end;
  if not SpacePagesOk(srcVa, pages) then begin Result := SP_E_RANGE; Exit; end;
  { thứ tự khoá cố định theo địa chỉ để hai bên không khoá chéo nhau }
  if h = s then begin a := h; b := nil; end else if QWord(h) < QWord(s) then begin a := h; b := s; end else begin a := s; b := h; end;
  MmPlat_Lock(a^.Lock); if b <> nil then MmPlat_Lock(b^.Lock);
  if (h^.State <> ST_ALIVE) or (s^.State <> ST_ALIVE) then r := SP_E_DYING
  else if h^.NV >= SP_MAX_VMAS then r := SP_E_LIMIT
  else if not Covered(s, srcVa, pages shl 12, M_SHAREABLE) then r := SP_E_FAULT
  else begin
    r := Place(h, hint, pages shl 12, at);
    if r = SP_OK then begin r := MapCore(h, at, pages, VMA_SHARED, 0, SRC_REF, nil, srcVa, s); if r = SP_OK then va := at; end;
  end;
  if b <> nil then MmPlat_Unlock(b^.Lock); MmPlat_Unlock(a^.Lock);
  Result := r;
end;

function Space_MapImage(sp: Pointer; va, pages: QWord; kind: Byte; skip: QWord; data: PByte; dataLen: QWord): Integer;
var h: PHdr; r: Integer; p, ph, off, n, done: QWord; perm: Cardinal;
begin
  if (kind <> VMA_CODE) and (kind <> VMA_RODATA) and (kind <> VMA_DATA) then begin Result := SP_E_KIND; Exit; end;
  if not SpacePagesOk(va, pages) then begin Result := SP_E_RANGE; Exit; end;
  if (skip > (pages shl 12)) or (dataLen > (pages shl 12) - skip) or ((dataLen > 0) and (data = nil)) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  if h^.NV >= SP_MAX_VMAS then r := SP_E_LIMIT
  else if not RangeFree(h, va, pages shl 12) then r := SP_E_OVERLAP
  else begin
    r := MapCore(h, va, pages, kind, 0, SRC_ANON, nil, 0, nil);
    if r = SP_OK then begin
      done := 0;
      while done < dataLen do begin
        p := (va + skip + done) and not QWord(4095); off := (va + skip + done) - p;
        if not MmArch_GetLeaf(h^.Root, p, ph, perm) then begin r := SP_E_FAULT; Break; end;   { không thể xảy ra: vừa map }
        n := 4096 - off; if n > dataLen - done then n := dataLen - done;
        CopyBytes(PByte(MmArch_FrameVirt(ph)) + off, data + done, n);
        done := done + n;
      end;
    end;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

function Space_Root(sp: Pointer): QWord;
var h: PHdr;
begin
  h := GetHdr(sp);
  if h = nil then Result := 0 else Result := h^.Root;
end;

function Space_FromRoot(root: QWord): Pointer;
var i: Integer;
begin
  Result := nil;
  MmPlat_Lock(RegLock);
  for i := 0 to REG_MAX - 1 do if (Reg[i] <> nil) and (Reg[i]^.Root = root) then begin Result := Reg[i]; Break; end;
  MmPlat_Unlock(RegLock);
end;

function Space_Release(sp: Pointer): Integer;
var h: PHdr; f: QWord;
begin
  h := GetHdr(sp);
  if h = nil then begin Result := SP_E_BADSPACE; Exit; end;
  MmPlat_Lock(h^.Lock);
  if h^.CoreMask <> 0 then begin MmPlat_Unlock(h^.Lock); Result := SP_E_BUSY; Exit; end;
  RegRemove(h);
  f := h^.SelfPhys; h^.Magic := 0;
  MmPlat_Unlock(h^.Lock);
  FreeHdr(f);
  Result := SP_OK;
end;

function Space_MapFixed(sp: Pointer; va, pages: QWord; kind: Byte; frames: PQWord): Integer;
var h: PHdr; r: Integer; i: QWord;
begin
  if (kind > VMA_GUARD) or (kind = VMA_SHARED) or (kind = VMA_MMIO) or (kind = VMA_DMA) then begin Result := SP_E_KIND; Exit; end;
  if not SpacePagesOk(va, pages) then begin Result := SP_E_RANGE; Exit; end;
  if (frames <> nil) and (kind = VMA_GUARD) then begin Result := SP_E_KIND; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  if h^.NV >= SP_MAX_VMAS then r := SP_E_LIMIT
  else if not RangeFree(h, va, pages shl 12) then r := SP_E_OVERLAP
  else if frames = nil then r := MapCore(h, va, pages, kind, 0, SRC_ANON, nil, 0, nil)
  else r := MapCore(h, va, pages, kind, 0, SRC_ADOPT, frames, 0, nil);
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

function Space_UnmapEx(sp: Pointer; va, pages: QWord; var freed: QWord): Integer;
var h: PHdr; r: Integer; e, n, p, j: QWord; i: Integer; x: PVma;
begin
  freed := 0;
  if not SpacePagesOk(va, pages) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  e := va + pages * 4096;
  { cắt giữa một VMA cần thêm một ô }
  i := LowerBound(h, va);
  if (h^.NV >= SP_MAX_VMAS) and (i < Integer(h^.NV)) and (V(h, i)^.Lo < va) and (V(h, i)^.Hi > e) then r := SP_E_LIMIT
  else begin
    SplitAt(h, va); SplitAt(h, e);
    i := LowerBound(h, va);
    while (i < Integer(h^.NV)) and (V(h, i)^.Lo < e) do begin
      x := V(h, i);
      if x^.Kind <> VMA_GUARD then begin
        n := (x^.Hi - x^.Lo) shr 12; j := 0;
        while j < n do begin
          p := MmArch_ClearLeaf(h^.Root, x^.Lo + j * 4096);
          MmArch_FlushLocal(x^.Lo + j * 4096);
          if x^.Owned <> 0 then begin Dec(h^.DataPages); if p <> 0 then begin MmFrame_Free(p); Inc(freed); end; end;
          Inc(j);
        end;
      end;
      RemoveAt(h, i);
    end;
    r := SP_OK;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

function Space_Unmap(sp: Pointer; va, pages: QWord): Integer;
var freed: QWord;
begin Result := Space_UnmapEx(sp, va, pages, freed); end;

function Space_Protect(sp: Pointer; va, pages: QWord; kind: Byte): Integer;
var h: PHdr; r: Integer; nt: Cardinal; e, j, n, ph: QWord; i, need: Integer; x: PVma; np, op: Cardinal; ok: Boolean;
begin
  if (kind > VMA_GUARD) then begin Result := SP_E_KIND; Exit; end;
  if not SpacePagesOk(va, pages) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  e := va + pages * 4096;
  if not Covered(h, va, pages shl 12, M_ALL_BUT_GUARD or (1 shl VMA_GUARD)) then r := SP_E_FAULT
  else begin
    { đổi chỉ trong cùng họ }
    ok := True; i := LowerBound(h, va);
    while ok and (i < Integer(h^.NV)) and (V(h, i)^.Lo < e) do begin
      if Family(V(h, i)^.Kind) <> Family(kind) then ok := False;
      Inc(i);
    end;
    need := 0;
    if Cuts(h, va) then Inc(need);
    if Cuts(h, e) then Inc(need);
    if not ok then r := SP_E_KIND
    else if Integer(h^.NV) + need > SP_MAX_VMAS then r := SP_E_LIMIT
    else begin
      SplitAt(h, va); SplitAt(h, e);
      np := SpaceKindPerm(kind);
      { bước 1: đổi quyền lá; nếu hỏng thì hoàn lại những trang đã đổi }
      i := LowerBound(h, va); r := SP_OK;
      while (r = SP_OK) and (i < Integer(h^.NV)) and (V(h, i)^.Lo < e) do begin
        x := V(h, i);
        if x^.Kind <> VMA_GUARD then begin
          n := (x^.Hi - x^.Lo) shr 12; j := 0;
          while j < n do begin
            if MmArch_GetLeaf(h^.Root, x^.Lo + j * 4096, ph, op) and (op <> np) then begin
              if MmArch_SetLeaf(h^.Root, x^.Lo + j * 4096, ph, np, nt) <> ARCH_OK then begin r := SP_E_NOMEM; Break; end;
              MmArch_FlushLocal(x^.Lo + j * 4096);
            end;
            Inc(j);
          end;
          if r <> SP_OK then begin
            { hoàn lại các trang trước j trong VMA này và mọi VMA trước đó }
            while j > 0 do begin Dec(j); if MmArch_GetLeaf(h^.Root, x^.Lo + j * 4096, ph, op) then MmArch_SetLeaf(h^.Root, x^.Lo + j * 4096, ph, SpaceKindPerm(x^.Kind), nt); end;
            while i > LowerBound(h, va) do begin
              Dec(i); x := V(h, i);
              if x^.Kind = VMA_GUARD then Continue;
              n := (x^.Hi - x^.Lo) shr 12; j := 0;
              while j < n do begin
                if MmArch_GetLeaf(h^.Root, x^.Lo + j * 4096, ph, op) then MmArch_SetLeaf(h^.Root, x^.Lo + j * 4096, ph, SpaceKindPerm(x^.Kind), nt);
                Inc(j);
              end;
            end;
            Break;
          end;
        end;
        Inc(i);
      end;
      { bước 2: chỉ khi mọi lá đã đổi mới đổi loại vùng }
      if r = SP_OK then begin
        i := LowerBound(h, va);
        while (i < Integer(h^.NV)) and (V(h, i)^.Lo < e) do begin V(h, i)^.Kind := kind; Inc(i); end;
      end;
    end;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

{ Một trang user có đọc/ghi được không? Trả khung (đã gồm offset). Gọi khi đang giữ khoá. }
function PageAccess(h: PHdr; va: QWord; write: Boolean; var phys: QWord): Boolean;
var i: Integer; perm: Cardinal; k: Byte; pg: QWord;
begin
  Result := False;
  i := LowerBound(h, va);
  if (i >= Integer(h^.NV)) or (V(h, i)^.Lo > va) then Exit;
  k := V(h, i)^.Kind;
  if (k = VMA_GUARD) or (k = VMA_MMIO) then Exit;
  perm := SpaceKindPerm(k);
  if write and ((perm and PERM_W) = 0) then Exit;
  if not MmArch_GetLeaf(h^.Root, va and not QWord(4095), pg, perm) then Exit;
  phys := pg; Result := True;
end;

function CopyCore(sp: Pointer; uva: QWord; buf: PByte; len: QWord; write: Boolean): Integer;
var h: PHdr; r: Integer; p, ph, off, n, done: QWord;
begin
  if len = 0 then begin Result := SP_OK; Exit; end;
  if (len > SP_MAX_COPY) or not SpaceRangeOk(uva, len) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  { pass 1: cả khoảng phải truy cập được, rồi mới chép: không chép dở }
  p := uva and not QWord(4095);
  while p < uva + len do begin
    if not PageAccess(h, p, write, ph) then begin MmPlat_Unlock(h^.Lock); Result := SP_E_FAULT; Exit; end;
    p := p + 4096;
  end;
  done := 0;
  while done < len do begin
    p := (uva + done) and not QWord(4095); off := (uva + done) - p;
    PageAccess(h, p, write, ph);
    n := 4096 - off; if n > len - done then n := len - done;
    if write then CopyBytes(PByte(MmArch_FrameVirt(ph)) + off, @buf[done], n)
    else CopyBytes(@buf[done], PByte(MmArch_FrameVirt(ph)) + off, n);
    done := done + n;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := SP_OK;
end;

function Space_Accessible(sp: Pointer; va, len: QWord; write: Boolean): Integer;
var h: PHdr; r: Integer; p, ph: QWord;
begin
  if len = 0 then begin Result := SP_OK; Exit; end;
  if not SpaceRangeOk(va, len) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  p := va and not QWord(4095);
  while p < va + len do begin
    if not PageAccess(h, p, write, ph) then begin MmPlat_Unlock(h^.Lock); Result := SP_E_FAULT; Exit; end;
    p := p + 4096;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := SP_OK;
end;

function Space_CopyFromUser(sp: Pointer; dst: Pointer; src, len: QWord): Integer;
begin Result := CopyCore(sp, src, PByte(dst), len, False); end;

function Space_CopyToUser(sp: Pointer; dst: QWord; src: Pointer; len: QWord): Integer;
begin Result := CopyCore(sp, dst, PByte(src), len, True); end;

function Space_UserStringLen(sp: Pointer; src, maxLen: QWord; var len: QWord): Integer;
var h: PHdr; r: Integer; pos, p, ph, off, e: QWord; b: PByte;
begin
  len := 0;
  if (maxLen = 0) or (maxLen > SP_MAX_COPY) or not SpaceRangeOk(src, 1) then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  pos := 0; r := SP_E_RANGE;
  while pos < maxLen do begin
    p := (src + pos) and not QWord(4095); off := (src + pos) - p;
    if not SpaceRangeOk(p, 4096) or not PageAccess(h, p, False, ph) then begin r := SP_E_FAULT; Break; end;
    b := PByte(MmArch_FrameVirt(ph)) + off;
    e := 4096 - off; if e > maxLen - pos then e := maxLen - pos;
    off := 0;
    while off < e do begin
      if b[off] = 0 then begin len := pos + off; r := SP_OK; Break; end;
      Inc(off);
    end;
    if r = SP_OK then Break;
    pos := pos + e;
  end;
  MmPlat_Unlock(h^.Lock);
  Result := r;
end;

function Space_Activate(sp: Pointer): Integer;
var h: PHdr; r: Integer; c: Cardinal;
begin
  c := MmPlat_CoreId;
  if c >= 64 then begin Result := SP_E_RANGE; Exit; end;
  r := Enter(sp, h); if r <> SP_OK then begin Result := r; Exit; end;
  h^.CoreMask := h^.CoreMask or (QWord(1) shl c);
  MmPlat_Unlock(h^.Lock);
  MmArch_Activate(h^.Root);
  Result := SP_OK;
end;

procedure Space_Deactivate(sp: Pointer);
var h: PHdr; c: Cardinal;
begin
  h := GetHdr(sp); c := MmPlat_CoreId;
  if (h = nil) or (c >= 64) then Exit;
  MmPlat_Lock(h^.Lock);
  h^.CoreMask := h^.CoreMask and not (QWord(1) shl c);
  MmPlat_Unlock(h^.Lock);
end;

function Space_Resolve(sp: Pointer; va: QWord; var phys: QWord; var kind: Byte): Integer;
var h: PHdr; i: Integer; pg: QWord; perm: Cardinal;
begin
  phys := 0; kind := 0;
  h := GetHdr(sp);
  if h = nil then begin Result := SP_E_BADSPACE; Exit; end;
  MmPlat_Lock(h^.Lock);
  Result := SP_E_FAULT;
  i := LowerBound(h, va);
  if (i < Integer(h^.NV)) and (V(h, i)^.Lo <= va) then begin
    kind := V(h, i)^.Kind;
    if kind = VMA_GUARD then Result := SP_OK
    else if MmArch_GetLeaf(h^.Root, va and not QWord(4095), pg, perm) then begin phys := pg + (va and 4095); Result := SP_OK; end;
  end;
  MmPlat_Unlock(h^.Lock);
end;

function Space_FramesUsed(sp: Pointer): QWord;
var h: PHdr;
begin
  h := GetHdr(sp);
  if h = nil then Result := 0 else Result := Used(h);
end;

function Space_VmaCount(sp: Pointer): Cardinal;
var h: PHdr;
begin
  h := GetHdr(sp);
  if h = nil then Result := 0 else Result := h^.NV;
end;

function Space_CheckInvariants(sp: Pointer): Cardinal;
var h: PHdr; i: Integer; x: PVma; bad: Cardinal; prev, p, ph: QWord; perm: Cardinal; owned, leaves, j, n: QWord; rf: Cardinal; k: Byte; o: Cardinal; r: Integer;
begin
  bad := 0;
  h := GetHdr(sp);
  if h = nil then begin Result := 1; Exit; end;
  MmPlat_Lock(h^.Lock);
  if h^.NV > SP_MAX_VMAS then Inc(bad);
  prev := MmArch_UserBottom; owned := 0; leaves := 0;
  for i := 0 to Integer(h^.NV) - 1 do begin
    x := V(h, i);
    { S1 }
    if (x^.Lo >= x^.Hi) or ((x^.Lo and 4095) <> 0) or ((x^.Hi and 4095) <> 0) or (x^.Lo < prev) or not SpaceRangeOk(x^.Lo, x^.Hi - x^.Lo) or (x^.Kind > VMA_GUARD) then begin Inc(bad); Continue; end;
    prev := x^.Hi;
    n := (x^.Hi - x^.Lo) shr 12; j := 0;
    if x^.Kind = VMA_GUARD then begin
      if x^.Owned <> 0 then Inc(bad);
      while j < n do begin if MmArch_GetLeaf(h^.Root, x^.Lo + j * 4096, ph, perm) then Inc(bad); Inc(j); end;   { S2: guard không có lá }
      Continue;
    end;
    if (x^.Owned <> 0) <> (x^.Kind <> VMA_MMIO) then Inc(bad);
    if x^.Owned <> 0 then owned := owned + n;
    while j < n do begin
      p := x^.Lo + j * 4096;
      if not MmArch_GetLeaf(h^.Root, p, ph, perm) then Inc(bad)               { S2 }
      else begin
        Inc(leaves);
        if perm <> SpaceKindPerm(x^.Kind) then Inc(bad);                       { S3 }
        if ((perm and PERM_W) <> 0) and ((perm and PERM_X) <> 0) then Inc(bad);
        r := MmFrame_Info(ph, rf, k, o);
        if x^.Kind = VMA_MMIO then begin if (r = MM_OK) or (r = MM_E_NOTUSED) then Inc(bad); end       { S8 }
        else if (r <> MM_OK) or (rf < 1) then Inc(bad);                         { S4 }
      end;
      Inc(j);
    end;
  end;
  if owned <> h^.DataPages then Inc(bad);                                      { S5 }
  if MmArch_LeafCount(h^.Root) <> leaves then Inc(bad);                        { lá không thuộc VMA nào }
  if Used(h) > h^.Limit then Inc(bad);
  MmPlat_Unlock(h^.Lock);
  Result := bad;
end;

var
  DebugOn: Boolean = True;
  Violations: QWord = 0;

procedure Space_SetDebug(on: Boolean); begin DebugOn := on; end;
function Space_DebugOn: Boolean; begin Result := DebugOn; end;
function Space_Violations: QWord; begin Result := Violations; end;

procedure Space_DebugCheck(sp: Pointer; what: PChar);
var bad: Cardinal; h: PHdr;
begin
  if (not DebugOn) or (sp = nil) then Exit;
  bad := Space_CheckInvariants(sp);
  if bad = 0 then Exit;
  Violations := Violations + bad;
  h := PHdr(sp);
  MmPlat_Log('SPACE INVARIANT: ');
  MmPlat_LogHex(bad);
  MmPlat_Log(' violation(s) after ');
  MmPlat_Log(what);
  MmPlat_Log(' (owner ');
  MmPlat_LogHex(h^.Owner);
  MmPlat_Log(', root ');
  MmPlat_LogHex(h^.Root);
  MmPlat_Log(')'#13#10);
end;

function Space_SelfTest: Integer;
var sp: Pointer; va, va2, len: QWord; f0: QWord; buf: array[0..15] of Byte; i: Integer; r: Integer;
begin
  f0 := MmFrame_FreeCount;
  if Space_Create(0, 64, sp) <> SP_OK then begin Result := 1; Exit; end;
  Result := 0;
  repeat
    if Space_MapAnon(sp, 0, 4, VMA_DATA, 0, va) <> SP_OK then begin Result := 2; Break; end;
    if va <> MmArch_UserBottom then begin Result := 3; Break; end;
    for i := 0 to 15 do buf[i] := i + 1;
    if Space_CopyToUser(sp, va + 4090, @buf, 16) <> SP_OK then begin Result := 4; Break; end;   { vắt qua ranh giới trang }
    for i := 0 to 15 do buf[i] := 0;
    if Space_CopyFromUser(sp, @buf, va + 4090, 16) <> SP_OK then begin Result := 5; Break; end;
    for i := 0 to 15 do if buf[i] <> i + 1 then Result := 6;
    if Result <> 0 then Break;
    if Space_MapAnon(sp, va + 4 * 4096, 1, VMA_GUARD, 0, va2) <> SP_OK then begin Result := 7; Break; end;
    if Space_CopyFromUser(sp, @buf, va + 4 * 4096, 4) <> SP_E_FAULT then begin Result := 8; Break; end;
    if Space_MapAnon(sp, 0, 1, VMA_CODE, 0, va2) <> SP_OK then begin Result := 9; Break; end;
    if Space_CopyToUser(sp, va2, @buf, 4) <> SP_E_FAULT then begin Result := 10; Break; end;   { CODE không ghi được }
    if Space_Protect(sp, va2, 1, VMA_DATA) <> SP_E_KIND then begin Result := 11; Break; end;    { W^X: không đổi CODE thành DATA }
    if Space_Unmap(sp, va + 4096, 2) <> SP_OK then begin Result := 12; Break; end;
    if Space_CopyFromUser(sp, @buf, va + 4096, 4) <> SP_E_FAULT then begin Result := 13; Break; end;
    if Space_CheckInvariants(sp) <> 0 then begin Result := 14; Break; end;
  until True;
  r := Space_Destroy(sp);
  if (Result = 0) and (r <> SP_OK) then Result := 15;
  if (Result = 0) and (MmFrame_FreeCount <> f0) then Result := 16;    { rò khung }
end;

end.
