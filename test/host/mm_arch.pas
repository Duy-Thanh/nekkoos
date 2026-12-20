{ MmArch giả cho test host: "bảng trang" là mảng (va, phys, perm). Cùng giao diện với bản x86_64/ARM64 thật (docs/design/mm_space.md §4).
  Mô phỏng cả khung bảng trung gian (một khung MMK_PAGETABLE cho mỗi vùng 2 MiB có lá) để kế toán khung khớp bản thật. }
unit mm_arch;
{$mode objfpc}{$H-}
interface
const
  ARCH_OK = 0; ARCH_E_NOMEM = -1; ARCH_E_RANGE = -2; ARCH_E_PERM = -3;
  PERM_R = 1; PERM_W = 2; PERM_X = 4; PERM_U = 8;
function  MmArch_NewRoot(owner: Cardinal; var root: QWord): Integer;
procedure MmArch_FreeRoot(root: QWord);
function  MmArch_SetLeaf(root, va, phys: QWord; perm: Cardinal): Integer;   { thay lá nếu đã có; không đụng khung cũ }
function  MmArch_ClearLeaf(root, va: QWord): QWord;                         { trả khung cũ hoặc 0 }
function  MmArch_GetLeaf(root, va: QWord; var phys: QWord; var perm: Cardinal): Boolean;
function  MmArch_LeafCount(root: QWord): QWord;
function  MmArch_TableFrames(root: QWord): QWord;                           { gồm khung gốc }
procedure MmArch_Activate(root: QWord);
procedure MmArch_FlushLocal(va: QWord);
function  MmArch_UserBottom: QWord;
function  MmArch_UserTop: QWord;
function  MmArch_FrameVirt(phys: QWord): Pointer;
var MmArchFailSetLeafIn: Int64 = -1;     { >= 0: lần SetLeaf thứ N (đếm ngược) trả NOMEM }
    MmArchActive: QWord = 0;
implementation
uses mm_platform, mm_frame;
const MAXL = 8192; MAXT = 1024;
type
  TRoot = record Used: Boolean; Owner: Cardinal; Frame: QWord; N, NT: Integer;
    Va, Ph: array[0..MAXL-1] of QWord; Pm: array[0..MAXL-1] of Cardinal;
    TVa, TFr: array[0..MAXT-1] of QWord; end;
  PRoot = ^TRoot;
var Roots: array[0..7] of PRoot;
function Find(root: QWord): PRoot;
var i: Integer;
begin
  Result := nil;
  for i := 0 to 7 do if (Roots[i] <> nil) and Roots[i]^.Used and (Roots[i]^.Frame = root) then Result := Roots[i];
end;
function MmArch_NewRoot(owner: Cardinal; var root: QWord): Integer;
var i: Integer; f: QWord;
begin
  for i := 0 to 7 do
    if (Roots[i] = nil) or not Roots[i]^.Used then begin
      f := MmFrame_Alloc(1, MMF_ZERO or MMF_KERNEL, MMK_PAGETABLE, owner);
      if f = 0 then begin Result := ARCH_E_NOMEM; Exit; end;
      if Roots[i] = nil then New(Roots[i]);
      FillChar(Roots[i]^, SizeOf(TRoot), 0);
      Roots[i]^.Used := True; Roots[i]^.Owner := owner; Roots[i]^.Frame := f;
      root := f; Result := ARCH_OK; Exit;
    end;
  Result := ARCH_E_NOMEM;
end;
procedure MmArch_FreeRoot(root: QWord);
var r: PRoot; i: Integer;
begin
  r := Find(root); if r = nil then Exit;
  for i := 0 to r^.NT - 1 do MmFrame_Free(r^.TFr[i]);
  MmFrame_Free(r^.Frame); r^.Used := False;
end;
function Idx(r: PRoot; va: QWord): Integer;
var i: Integer;
begin
  for i := 0 to r^.N - 1 do if r^.Va[i] = va then begin Result := i; Exit; end;
  Result := -1;
end;
function MmArch_SetLeaf(root, va, phys: QWord; perm: Cardinal): Integer;
var r: PRoot; i, t: Integer; f: QWord;
begin
  r := Find(root);
  if (r = nil) or (va and 4095 <> 0) or (phys and 4095 <> 0) or (va < MmArch_UserBottom) or (va >= MmArch_UserTop) then begin Result := ARCH_E_RANGE; Exit; end;
  if ((perm and PERM_W) <> 0) and ((perm and PERM_X) <> 0) then begin Result := ARCH_E_PERM; Exit; end;
  if (perm and PERM_U) = 0 then begin Result := ARCH_E_PERM; Exit; end;
  if MmArchFailSetLeafIn >= 0 then begin
    if MmArchFailSetLeafIn = 0 then begin MmArchFailSetLeafIn := -1; Result := ARCH_E_NOMEM; Exit; end;
    Dec(MmArchFailSetLeafIn);
  end;
  i := Idx(r, va);
  if i >= 0 then begin r^.Ph[i] := phys; r^.Pm[i] := perm; Result := ARCH_OK; Exit; end;
  if r^.N >= MAXL then begin Result := ARCH_E_NOMEM; Exit; end;
  t := -1;
  for i := 0 to r^.NT - 1 do if r^.TVa[i] = va shr 21 then t := i;
  if t < 0 then begin
    if r^.NT >= MAXT then begin Result := ARCH_E_NOMEM; Exit; end;
    f := MmFrame_Alloc(1, MMF_ZERO or MMF_KERNEL, MMK_PAGETABLE, r^.Owner);
    if f = 0 then begin Result := ARCH_E_NOMEM; Exit; end;
    r^.TVa[r^.NT] := va shr 21; r^.TFr[r^.NT] := f; Inc(r^.NT);
  end;
  r^.Va[r^.N] := va; r^.Ph[r^.N] := phys; r^.Pm[r^.N] := perm; Inc(r^.N);
  Result := ARCH_OK;
end;
function MmArch_ClearLeaf(root, va: QWord): QWord;
var r: PRoot; i: Integer;
begin
  Result := 0; r := Find(root); if r = nil then Exit;
  i := Idx(r, va); if i < 0 then Exit;
  Result := r^.Ph[i];
  r^.Va[i] := r^.Va[r^.N-1]; r^.Ph[i] := r^.Ph[r^.N-1]; r^.Pm[i] := r^.Pm[r^.N-1]; Dec(r^.N);
end;
function MmArch_GetLeaf(root, va: QWord; var phys: QWord; var perm: Cardinal): Boolean;
var r: PRoot; i: Integer;
begin
  Result := False; r := Find(root); if r = nil then Exit;
  i := Idx(r, va); if i < 0 then Exit;
  phys := r^.Ph[i]; perm := r^.Pm[i]; Result := True;
end;
function MmArch_LeafCount(root: QWord): QWord;
var r: PRoot;
begin r := Find(root); if r = nil then Result := 0 else Result := r^.N; end;
function MmArch_TableFrames(root: QWord): QWord;
var r: PRoot;
begin r := Find(root); if r = nil then Result := 0 else Result := 1 + r^.NT; end;
procedure MmArch_Activate(root: QWord); begin MmArchActive := root; end;
procedure MmArch_FlushLocal(va: QWord); begin end;
function MmArch_UserBottom: QWord; begin Result := $10000; end;
function MmArch_UserTop: QWord; begin Result := QWord(1) shl 47; end;
function MmArch_FrameVirt(phys: QWord): Pointer; begin Result := MmPlat_PhysToVirt(phys); end;
end.
