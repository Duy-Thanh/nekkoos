{
  MODULE: mm_arch (x86_64) - giao diện bảng trang của mm_space (docs/design/mm_space.md §4), bọc vmm.pas.
  Vùng user của mm_space là [2^39, 2^47): không bao giờ chạm entry PML4 số 0, nơi kernel chia sẻ ánh xạ danh tính.
  Mọi lỗi trả về tường minh (hết bộ nhớ, đường đi gặp trang lớn, entry dùng chung): không có đường im lặng.
}
unit mm_arch;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
const
  ARCH_OK = 0; ARCH_E_NOMEM = -1; ARCH_E_RANGE = -2; ARCH_E_PERM = -3;
  PERM_R = 1; PERM_W = 2; PERM_X = 4; PERM_U = 8;
function  MmArch_NewRoot(owner: Cardinal; var root: QWord): Integer;
procedure MmArch_FreeRoot(root: QWord);
function  MmArch_SetLeaf(root, va, phys: QWord; perm: Cardinal; var newTables: Cardinal): Integer;
function  MmArch_ClearLeaf(root, va: QWord): QWord;
function  MmArch_GetLeaf(root, va: QWord; var phys: QWord; var perm: Cardinal): Boolean;
function  MmArch_LeafCount(root: QWord): QWord;
procedure MmArch_Activate(root: QWord);
procedure MmArch_FlushLocal(va: QWord);
function  MmArch_UserBottom: QWord;
function  MmArch_UserTop: QWord;
function  MmArch_FrameVirt(phys: QWord): Pointer;
implementation
uses vmm;
const NX = QWord(1) shl 63;

function MmArch_NewRoot(owner: Cardinal; var root: QWord): Integer;
begin
  if Vmm_NewRoot(root) = VMM_OK then Result := ARCH_OK else Result := ARCH_E_NOMEM;
end;

procedure MmArch_FreeRoot(root: QWord);
begin Vmm_FreeUserTables(root); end;

function MmArch_SetLeaf(root, va, phys: QWord; perm: Cardinal; var newTables: Cardinal): Integer;
var fl: QWord; r: Integer;
begin
  newTables := 0;
  { hàng rào thứ hai của W^X, và mọi lá của user phải đọc được và có bit U }
  if ((perm and PERM_W) <> 0) and ((perm and PERM_X) <> 0) then begin Result := ARCH_E_PERM; Exit; end;
  if ((perm and PERM_R) = 0) or ((perm and PERM_U) = 0) then begin Result := ARCH_E_PERM; Exit; end;
  if va < MmArch_UserBottom then begin Result := ARCH_E_RANGE; Exit; end;
  fl := 1 or 4;                                   { P | U }
  if (perm and PERM_W) <> 0 then fl := fl or 2;
  if (perm and PERM_X) = 0 then fl := fl or NX;
  r := Vmm_SetLeaf(root, va, phys, fl, newTables);
  case r of
    VMM_OK: Result := ARCH_OK;
    VMM_E_NOMEM: Result := ARCH_E_NOMEM;
  else Result := ARCH_E_RANGE;
  end;
end;

function MmArch_ClearLeaf(root, va: QWord): QWord;
var ph, fl: QWord;
begin
  Result := 0;
  if (va < MmArch_UserBottom) or (va >= MmArch_UserTop) then Exit;
  if not Vmm_GetLeaf(root, va, ph, fl) then Exit;
  Result := Vmm_UnmapPageIn(va, Pointer(root));
end;

function MmArch_GetLeaf(root, va: QWord; var phys: QWord; var perm: Cardinal): Boolean;
var fl: QWord;
begin
  Result := False;
  if (va < MmArch_UserBottom) or (va >= MmArch_UserTop) then Exit;
  if not Vmm_GetLeaf(root, va, phys, fl) then Exit;
  perm := PERM_R;
  if (fl and 4) <> 0 then perm := perm or PERM_U;
  if (fl and 2) <> 0 then perm := perm or PERM_W;
  if (fl and NX) = 0 then perm := perm or PERM_X;
  Result := True;
end;

function MmArch_LeafCount(root: QWord): QWord;
begin Result := Vmm_CountUserLeaves(root); end;

procedure MmArch_Activate(root: QWord);
begin Vmm_LoadPml4(Pointer(root)); end;

procedure MmArch_FlushLocal(va: QWord);
begin Vmm_FlushTlb(Pointer(va)); end;

function MmArch_UserBottom: QWord; begin Result := QWord(1) shl 39; end;
function MmArch_UserTop: QWord; begin Result := QWord(1) shl 47; end;
function MmArch_FrameVirt(phys: QWord): Pointer; begin Result := Pointer(phys); end;
end.
