{
  MODULE: uvm - các thao tác bộ nhớ user mà syscall dùng, trên một không gian địa chỉ (tay cầm = gốc bảng trang).
  x86_64: đi qua mm_space (VMA, quyền theo loại vùng, kế toán). Các kiến trúc chưa có mm_arch (ARM64) giữ đường cũ
  qua Hal_*: hai nhánh chung một chỗ này để syscall_core không phải biết. Nhánh cũ biến mất ở bước 9 của R2.
  Mọi hàm trả False/0 khi thất bại và không để lại gì (không rò khung, không để lại ánh xạ dở).
}
unit uvm;
{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ `pages` trang khung mới (zero), đọc/ghi, không chạy được, bắt đầu đúng tại va (căn trang). }
function Uvm_AllocAnon(space, va, pages: QWord): Boolean;
{ Cửa sổ thanh ghi thiết bị: `pages` trang vật lý từ phys, không thuộc bộ cấp khung. }
function Uvm_MapDevice(space, va, phys, pages: QWord): Boolean;
{ Khung DMA liên tiếp do người gọi đã cấp: không gian nhận quyền sở hữu khi thành công. }
function Uvm_MapDma(space, va, phys, pages: QWord): Boolean;
{ Ngăn xếp user: `pages` trang zero, đọc/ghi, không chạy được (loại STACK). }
function Uvm_AllocStack(space, va, pages: QWord): Boolean;
{ Mảng khung do người gọi đã cấp (mỗi khung một chủ cho không gian này): nhận quyền sở hữu khi thành công,
  người gọi vẫn giữ khi thất bại. }
function Uvm_MapFrames(space, va: QWord; frames: PQWord; pages: QWord; writable: Boolean): Boolean;
{ Bỏ ánh xạ [va, va+pages); trả số khung đã trả lại. Chỗ trống trong khoảng không phải lỗi. }
function Uvm_Free(space, va, pages: QWord): QWord;
{ Cấp `pages` khung mới và map vào cả hai không gian: space tại va, target tại tva. }
function Uvm_AllocShared(space, va, pages, target, tva: QWord): Boolean;

{ ── Truy cập bộ nhớ user từ kernel: chỉ đi qua đây, không giữ con trỏ user qua một lần nhả khoá ── }
{ Khoảng [ptr, ptr+len) truy cập được trọn vẹn (không chép gì). Dùng trước khi làm việc không hoàn lại được. }
function Uvm_UserRangeOk(space, ptr, len: QWord; write: Boolean): Boolean;
function Uvm_CopyIn(space: QWord; dst: Pointer; src, len: QWord): Boolean;
function Uvm_CopyOut(space, dst: QWord; src: Pointer; len: QWord): Boolean;
{ Đọc tối đa maxChars ký tự UTF-16 từ src, không vượt ranh giới trang, dừng ở NUL (không tính). got = số ký tự
  đã chép; hitNul = gặp NUL. False nếu ngay ký tự đầu đã không đọc được. }
function Uvm_CopyWChunk(space: QWord; dst: PWord; src, maxChars: QWord; var got: QWord; var hitNul: Boolean): Boolean;
{ Chuỗi UTF-16 kết thúc NUL, NUL phải nằm trong maxChars ký tự đầu; dst có chỗ cho maxChars + 1. }
function Uvm_CopyWString(space: QWord; dst: PWord; src, maxChars: QWord): Boolean;

implementation

uses arch_hal, pmm, libc{$IFDEF CPUX86_64}, mm_space{$ENDIF};

const PAGE = 4096;

{$IFDEF CPUX86_64}

function Uvm_AllocAnon(space, va, pages: QWord): Boolean;
var sp: Pointer; got: QWord;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_MapAnon(sp, va, pages, VMA_HEAP, 0, got) = SP_OK);
  Space_DebugCheck(sp, 'AllocAnon');
end;

function Uvm_AllocStack(space, va, pages: QWord): Boolean;
var sp: Pointer; got: QWord;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_MapAnon(sp, va, pages, VMA_STACK, 0, got) = SP_OK);
  Space_DebugCheck(sp, 'AllocStack');
end;

function Uvm_MapDevice(space, va, phys, pages: QWord): Boolean;
var sp: Pointer; got: QWord;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_MapPhys(sp, va, phys, pages, VMA_MMIO, got) = SP_OK);
  Space_DebugCheck(sp, 'MapDevice');
end;

function Uvm_MapDma(space, va, phys, pages: QWord): Boolean;
var sp: Pointer; got: QWord;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_MapPhys(sp, va, phys, pages, VMA_DMA, got) = SP_OK);
  Space_DebugCheck(sp, 'MapDma');
end;

function Uvm_MapFrames(space, va: QWord; frames: PQWord; pages: QWord; writable: Boolean): Boolean;
var sp: Pointer; k: Byte;
begin
  sp := Space_FromRoot(space);
  if writable then k := VMA_DATA else k := VMA_RODATA;
  Result := (sp <> nil) and (Space_MapFixed(sp, va, pages, k, frames) = SP_OK);
  Space_DebugCheck(sp, 'MapFrames');
end;

function Uvm_Free(space, va, pages: QWord): QWord;
var sp: Pointer; freed: QWord;
begin
  Result := 0;
  sp := Space_FromRoot(space);
  if sp = nil then Exit;
  if Space_UnmapEx(sp, va, pages, freed) = SP_OK then Result := freed;
  Space_DebugCheck(sp, 'Free');
end;

function Uvm_AllocShared(space, va, pages, target, tva: QWord): Boolean;
var sp, tsp: Pointer; got: QWord; freed: QWord;
begin
  Result := False;
  sp := Space_FromRoot(space); tsp := Space_FromRoot(target);
  if (sp = nil) or (tsp = nil) then Exit;
  if Space_MapAnon(sp, va, pages, VMA_HEAP, 0, got) <> SP_OK then Exit;
  if Space_MapShared(tsp, sp, va, pages, tva, got) <> SP_OK then
  begin
    Space_UnmapEx(sp, va, pages, freed);
    Exit;
  end;
  Result := True;
  Space_DebugCheck(sp, 'AllocShared(src)');
  Space_DebugCheck(tsp, 'AllocShared(dst)');
end;

function RawRangeOk(space, ptr, len: QWord; write: Boolean): Boolean;
var sp: Pointer;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_Accessible(sp, ptr, len, write) = SP_OK);
end;

function RawIn(space: QWord; dst: Pointer; src, len: QWord): Boolean;
var sp: Pointer;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_CopyFromUser(sp, dst, src, len) = SP_OK);
end;

function RawOut(space, dst: QWord; src: Pointer; len: QWord): Boolean;
var sp: Pointer;
begin
  sp := Space_FromRoot(space);
  Result := (sp <> nil) and (Space_CopyToUser(sp, dst, src, len) = SP_OK);
end;

const RAW_CHUNK = SP_MAX_COPY;

{$ELSE}

function RawRangeOk(space, ptr, len: QWord; write: Boolean): Boolean;
begin
  Result := Hal_IsUserRangeOk(space, ptr, len, write);
end;

function RawIn(space: QWord; dst: Pointer; src, len: QWord): Boolean;
begin
  Result := Hal_IsUserRangeOk(space, src, len, False);
  if Result then MemCopy(dst, Pointer(src), Cardinal(len));
end;

function RawOut(space, dst: QWord; src: Pointer; len: QWord): Boolean;
begin
  Result := Hal_IsUserRangeOk(space, dst, len, True);
  if Result then MemCopy(Pointer(dst), src, Cardinal(len));
end;

const RAW_CHUNK = 65536;

function Uvm_AllocAnon(space, va, pages: QWord): Boolean;
var p, f: QWord;
begin
  Result := False;
  for p := 0 to pages - 1 do
  begin
    f := QWord(Pmm_AllocatePage);
    if f = 0 then begin Uvm_Free(space, va, p); Exit; end;
    Hal_MapPageIn(f, va + p * PAGE, HAL_MAP_USER_RW, space);
  end;
  Result := True;
end;

function Uvm_AllocStack(space, va, pages: QWord): Boolean;
begin
  Result := Uvm_AllocAnon(space, va, pages);
end;

function Uvm_MapDevice(space, va, phys, pages: QWord): Boolean;
var p: QWord;
begin
  for p := 0 to pages - 1 do Hal_MapPageIn(phys + p * PAGE, va + p * PAGE, HAL_MAP_USER_DEVICE, space);
  Result := True;
end;

function Uvm_MapDma(space, va, phys, pages: QWord): Boolean;
var p: QWord;
begin
  for p := 0 to pages - 1 do Hal_MapPageIn(phys + p * PAGE, va + p * PAGE, HAL_MAP_USER_RW, space);
  Result := True;
end;

function Uvm_MapFrames(space, va: QWord; frames: PQWord; pages: QWord; writable: Boolean): Boolean;
var p: QWord; perms: QWord;
begin
  if writable then perms := HAL_MAP_USER_RW else perms := HAL_MAP_USER_RO;
  for p := 0 to pages - 1 do Hal_MapPageIn(frames[p], va + p * PAGE, perms, space);
  Result := True;
end;

function Uvm_Free(space, va, pages: QWord): QWord;
var i, phys: QWord;
begin
  Result := 0;
  for i := 0 to pages - 1 do
  begin
    phys := Hal_UnmapPage(space, va + i * PAGE);
    if phys <> 0 then begin Pmm_FreePage(Pointer(phys)); Inc(Result); end;
  end;
end;

function Uvm_AllocShared(space, va, pages, target, tva: QWord): Boolean;
var phys, p: QWord;
begin
  Result := False;
  phys := QWord(Pmm_AllocateContiguousPages(pages));
  if phys = 0 then Exit;
  for p := 0 to pages - 1 do
  begin
    Hal_MapPageIn(phys + p * PAGE, va + p * PAGE, HAL_MAP_USER_RW, space);
    if Pmm_RefPage(Pointer(phys + p * PAGE)) then
      Hal_MapPageIn(phys + p * PAGE, tva + p * PAGE, HAL_MAP_USER_RW, target);
  end;
  Result := True;
end;

{$ENDIF}

function Uvm_UserRangeOk(space, ptr, len: QWord; write: Boolean): Boolean;
begin
  Result := RawRangeOk(space, ptr, len, write);
end;

function Uvm_CopyIn(space: QWord; dst: Pointer; src, len: QWord): Boolean;
var n, done: QWord;
begin
  Result := False; done := 0;
  if len = 0 then begin Result := True; Exit; end;
  if src + len < src then Exit;
  while done < len do
  begin
    n := len - done; if n > RAW_CHUNK then n := RAW_CHUNK;
    if not RawIn(space, PByte(dst) + done, src + done, n) then Exit;
    done := done + n;
  end;
  Result := True;
end;

function Uvm_CopyOut(space, dst: QWord; src: Pointer; len: QWord): Boolean;
var n, done: QWord;
begin
  Result := False; done := 0;
  if len = 0 then begin Result := True; Exit; end;
  if dst + len < dst then Exit;
  while done < len do
  begin
    n := len - done; if n > RAW_CHUNK then n := RAW_CHUNK;
    if not RawOut(space, dst + done, PByte(src) + done, n) then Exit;
    done := done + n;
  end;
  Result := True;
end;

function Uvm_CopyWChunk(space: QWord; dst: PWord; src, maxChars: QWord; var got: QWord; var hitNul: Boolean): Boolean;
var n, i: QWord;
begin
  got := 0; hitNul := False; Result := False;
  if ((src and 1) <> 0) or (maxChars = 0) then Exit;
  n := (PAGE - (src and (PAGE - 1))) div 2;          { ký tự còn lại trong trang }
  if n > maxChars then n := maxChars;
  if not RawIn(space, dst, src, n * 2) then Exit;
  i := 0;
  while (i < n) and (dst[i] <> 0) do Inc(i);
  got := i; hitNul := i < n; Result := True;
end;

function Uvm_CopyWString(space: QWord; dst: PWord; src, maxChars: QWord): Boolean;
var at, total, got: QWord; nul: Boolean;
begin
  Result := False; total := 0; at := src;
  while total < maxChars do
  begin
    if not Uvm_CopyWChunk(space, dst + total, at, maxChars - total, got, nul) then Exit;
    total := total + got; at := at + got * 2;
    if nul then begin dst[total] := 0; Result := True; Exit; end;
  end;
end;

end.
