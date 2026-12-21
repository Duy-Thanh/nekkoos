{
  MODULE: kheap - heap kernel (R3). Thay heap.pas.
  Slab cho đối tượng nhỏ (6 cỡ), khối lớn xin thẳng mm_frame; mọi khối có tiêu đề 32 byte phía trước và redzone 8 byte
  phía sau; bắt double-free, con trỏ lạ, tràn ghi (redzone), và (khi KHEAP_DEBUG) dùng sau free.
  Hết bộ nhớ trả nil. Không phụ thuộc phần cứng: chỉ dùng mm_platform và mm_frame.
}
unit kheap;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}

interface

const
  KH_OK = 0;
  KH_E_BADPTR = -1;     { không phải con trỏ do Kheap_Alloc cấp }
  KH_E_DOUBLE = -2;     { đã free rồi }
  KH_E_OVERRUN = -3;    { redzone sau khối bị ghi đè; khối vẫn được trả }
  KH_E_CORRUPT = -4;    { tiêu đề hỏng }

{ size = 0 hoặc hết bộ nhớ: nil. tag chỉ để báo cáo rò. Khối trả về căn 16 byte; nội dung không được xoá trừ khi
  zero = True (hoặc KHEAP_DEBUG: tô $CD). }
function  Kheap_Alloc(size: QWord; tag: Cardinal; zero: Boolean): Pointer;
function  Kheap_Free(p: Pointer): Integer;
{ Free + báo lỗi ra serial (KHEAP: ...) khi không phải KH_OK. Dành cho chỗ không có cách xử lý nào khác. }
procedure Kheap_Release(p: Pointer);
function  Kheap_SizeOf(p: Pointer): QWord;            { 0 nếu không hợp lệ }
function  Kheap_LiveCount: QWord;                     { số khối đang sống }
function  Kheap_LiveBytes: QWord;                     { tổng byte người dùng yêu cầu đang sống }
function  Kheap_LiveByTag(tag: Cardinal): QWord;
function  Kheap_UseAfterFreeHits: QWord;              { số lần phát hiện khối free bị ghi (chỉ khi debug) }
function  Kheap_FramesHeld: QWord;                    { khung đang giữ từ mm_frame }
function  Kheap_CheckInvariants: Cardinal;            { duyệt mọi slab và khối lớn; trả số vi phạm }
procedure Kheap_SetDebug(on: Boolean);
{ Chỉ cho test host: quên mọi trạng thái (khi RAM giả được dựng lại). }
procedure Kheap_ResetForTest;

implementation

uses mm_platform, mm_frame;

const
  HDR = 32;                       { tiêu đề đối tượng }
  RZ = 8;                         { redzone sau }
  SLAB_HDR = 64;
  SLAB_PAGES = 4;
  SLAB_BYTES = SLAB_PAGES * 4096;
  NCLASS = 6;
  LARGE_HDR = 64;                 { khối lớn: 32 byte liên kết + 32 byte tiêu đề đối tượng }
  M_ALLOC = $A110C8ED;
  M_FREE = $F4EEF4EE;
  M_SLAB = $51AB51AB;
  M_LARGE = $1A46E000;
  RZ_BYTE = $5A;
  POISON_FREE = $DD;
  POISON_NEW = $CD;
  KIND_SMALL = 1;
  KIND_LARGE = 2;
  FREED_TAG = $F4EED000;

  ClassSize: array[0..NCLASS - 1] of Cardinal = (64, 128, 256, 512, 1024, 2048);

type
  PObj = ^TObj;
  TObj = packed record           { 32 byte, ngay trước phần người dùng }
    Magic: Cardinal; Kind: Cardinal;
    Owner: QWord;                { slab (nhỏ) hoặc đầu khối (lớn) }
    Size: QWord;                 { byte người dùng yêu cầu; slot rảnh: con trỏ slot rảnh kế }
    Tag: Cardinal; Pad: Cardinal;
  end;
  PSlab = ^TSlab;
  TSlab = packed record          { 64 byte, đầu mỗi slab }
    Magic: Cardinal; Cls: Cardinal;
    SlotSize: Cardinal; NSlots: Cardinal;
    NFree: Cardinal; Pad: Cardinal;
    FreeHead: QWord;             { slot rảnh đầu }
    Next, Prev: QWord;
    InFull: QWord;               { 1 nếu đang ở danh sách đầy }
    Phys: QWord;                 { địa chỉ vật lý của slab, để trả khung }
  end;
  PLarge = ^TLarge;
  TLarge = packed record         { 32 byte đầu khối lớn }
    Magic: Cardinal; Pages: Cardinal;
    Next, Prev: QWord;
    Phys: QWord;
  end;

var
  Lock: Cardinal = 0;
  Partial: array[0..NCLASS - 1] of QWord;     { slab còn chỗ }
  Full: array[0..NCLASS - 1] of QWord;
  LargeHead: QWord = 0;
  Live: QWord = 0;
  LiveBytes: QWord = 0;
  Frames: QWord = 0;
  Debug: Boolean = False;
  UafHits: QWord = 0;

procedure Kheap_SetDebug(on: Boolean); begin Debug := on; end;

procedure Kheap_ResetForTest;
var c: Integer;
begin
  for c := 0 to NCLASS - 1 do begin Partial[c] := 0; Full[c] := 0; end;
  LargeHead := 0; Live := 0; LiveBytes := 0; Frames := 0; UafHits := 0; Debug := False; Lock := 0;
end;

procedure Fill(p: PByte; v: Byte; n: QWord);
var i: QWord;
begin i := 0; while i < n do begin p[i] := v; Inc(i); end; end;

function ClassFor(total: QWord): Integer;
var i: Integer;
begin
  for i := 0 to NCLASS - 1 do if total <= ClassSize[i] then begin Result := i; Exit; end;
  Result := -1;
end;

procedure ListRemove(var head: QWord; s: PSlab);
begin
  if s^.Prev <> 0 then PSlab(s^.Prev)^.Next := s^.Next else head := s^.Next;
  if s^.Next <> 0 then PSlab(s^.Next)^.Prev := s^.Prev;
  s^.Next := 0; s^.Prev := 0;
end;

procedure ListPush(var head: QWord; s: PSlab);
begin
  s^.Prev := 0; s^.Next := head;
  if head <> 0 then PSlab(head)^.Prev := QWord(s);
  head := QWord(s);
end;

function NewSlab(c: Integer): PSlab;
var base: QWord; s: PSlab; i, n: Cardinal; slot: PObj; sz: Cardinal;
begin
  Result := nil;
  base := MmFrame_Alloc(SLAB_PAGES, MMF_KERNEL, MMK_KERNEL, 0);
  if base = 0 then Exit;
  Frames := Frames + SLAB_PAGES;
  s := PSlab(MmPlat_PhysToVirt(base));
  sz := ClassSize[c];
  n := (SLAB_BYTES - SLAB_HDR) div sz;
  s^.Magic := M_SLAB; s^.Cls := c; s^.SlotSize := sz; s^.NSlots := n; s^.NFree := n;
  s^.Next := 0; s^.Prev := 0; s^.InFull := 0; s^.FreeHead := 0; s^.Phys := base;
  i := n;
  while i > 0 do begin                   { dựng danh sách rảnh, slot 0 ở đầu }
    Dec(i);
    slot := PObj(PByte(s) + SLAB_HDR + QWord(i) * sz);
    slot^.Magic := M_FREE; slot^.Kind := KIND_SMALL; slot^.Owner := QWord(s);
    slot^.Size := s^.FreeHead; slot^.Tag := 0;
    s^.FreeHead := QWord(slot);
  end;
  Result := s;
end;

function Kheap_Alloc(size: QWord; tag: Cardinal; zero: Boolean): Pointer;
var c, k: Integer; s: PSlab; o: PObj; p: PByte; pages: QWord; base: QWord; L: PLarge; total: QWord;
begin
  Result := nil;
  if (size = 0) or (size > QWord(1) shl 40) then Exit;
  total := HDR + size + RZ;
  c := ClassFor(total);
  MmPlat_Lock(Lock);
  if c >= 0 then begin
    s := PSlab(Partial[c]);
    if s = nil then begin
      s := NewSlab(c);
      if s = nil then begin MmPlat_Unlock(Lock); Exit; end;
      ListPush(Partial[c], s);
    end;
    o := PObj(s^.FreeHead);
    s^.FreeHead := o^.Size; Dec(s^.NFree);
    if s^.NFree = 0 then begin ListRemove(Partial[c], s); s^.InFull := 1; ListPush(Full[c], s); end;
    p := PByte(o) + HDR;
    if Debug then begin
      { slot đã từng free phải còn nguyên mẫu tô: nếu không, ai đó đã ghi vào khối sau khi free }
      if o^.Tag = FREED_TAG then
        for k := 0 to Integer(s^.SlotSize - HDR) - 1 do
          if p[k] <> POISON_FREE then begin Inc(UafHits); Break; end;
      Fill(p, POISON_NEW, s^.SlotSize - HDR);
    end;
    o^.Magic := M_ALLOC; o^.Kind := KIND_SMALL; o^.Owner := QWord(s); o^.Size := size; o^.Tag := tag;
  end else begin
    pages := (LARGE_HDR + size + RZ + 4095) div 4096;
    if pages > $FFFFFFFF then begin MmPlat_Unlock(Lock); Exit; end;
    base := MmFrame_Alloc(pages, MMF_KERNEL, MMK_KERNEL, 0);
    if base = 0 then begin MmPlat_Unlock(Lock); Exit; end;
    Frames := Frames + pages;
    L := PLarge(MmPlat_PhysToVirt(base));
    L^.Magic := M_LARGE; L^.Pages := pages; L^.Phys := base; L^.Prev := 0; L^.Next := LargeHead;
    if LargeHead <> 0 then PLarge(LargeHead)^.Prev := QWord(L);
    LargeHead := QWord(L);
    o := PObj(PByte(L) + 32);
    o^.Magic := M_ALLOC; o^.Kind := KIND_LARGE; o^.Owner := QWord(L); o^.Size := size; o^.Tag := tag;
    p := PByte(o) + HDR;
    if Debug then Fill(p, POISON_NEW, size);
  end;
  Fill(p + size, RZ_BYTE, RZ);
  if zero then Fill(p, 0, size);
  Inc(Live); LiveBytes := LiveBytes + size;
  MmPlat_Unlock(Lock);
  Result := p;
end;

{ Tìm tiêu đề hợp lệ của p; trả nil + mã lỗi. Gọi khi đang giữ khoá. }
function Locate(p: Pointer; var err: Integer): PObj;
var o: PObj; s: PSlab; L: PLarge; off: QWord;
begin
  Result := nil; err := KH_E_BADPTR;
  if (p = nil) or ((QWord(p) and 15) <> 0) then Exit;
  o := PObj(PByte(p) - HDR);
  if o^.Magic = M_FREE then begin err := KH_E_DOUBLE; Exit; end;
  if o^.Magic <> M_ALLOC then Exit;
  if o^.Kind = KIND_SMALL then begin
    s := PSlab(o^.Owner);
    if (QWord(o) < QWord(s) + SLAB_HDR) or (QWord(o) >= QWord(s) + SLAB_BYTES) then begin err := KH_E_CORRUPT; Exit; end;
    if s^.Magic <> M_SLAB then begin err := KH_E_CORRUPT; Exit; end;
    off := QWord(o) - QWord(s) - SLAB_HDR;
    if (off mod s^.SlotSize) <> 0 then Exit;
  end else if o^.Kind = KIND_LARGE then begin
    L := PLarge(o^.Owner);
    if (QWord(L) + 32 <> QWord(o)) or (L^.Magic <> M_LARGE) then begin err := KH_E_CORRUPT; Exit; end;
  end else begin err := KH_E_CORRUPT; Exit; end;
  Result := o; err := KH_OK;
end;

function Kheap_Free(p: Pointer): Integer;
var o: PObj; err, i: Integer; s: PSlab; L: PLarge; size: QWord; rzOk: Boolean; q: PByte; pages: QWord; c: Integer; phys0: QWord;
begin
  MmPlat_Lock(Lock);
  o := Locate(p, err);
  if o = nil then begin MmPlat_Unlock(Lock); Result := err; Exit; end;
  size := o^.Size; q := PByte(p); rzOk := True;
  for i := 0 to RZ - 1 do if q[size + QWord(i)] <> RZ_BYTE then rzOk := False;
  Dec(Live); LiveBytes := LiveBytes - size;
  if o^.Kind = KIND_SMALL then begin
    s := PSlab(o^.Owner); c := Integer(s^.Cls);
    o^.Magic := M_FREE; o^.Size := s^.FreeHead; s^.FreeHead := QWord(o);
    o^.Tag := FREED_TAG;
    if Debug then Fill(q, POISON_FREE, s^.SlotSize - HDR);
    Inc(s^.NFree);
    if s^.InFull <> 0 then begin ListRemove(Full[c], s); s^.InFull := 0; ListPush(Partial[c], s); end;
    if (s^.NFree = s^.NSlots) and ((Partial[c] <> QWord(s)) or (s^.Next <> 0)) then begin   { còn slab khác: trả khung }
      pages := SLAB_PAGES; phys0 := s^.Phys;
      ListRemove(Partial[c], s); s^.Magic := 0;
      Frames := Frames - pages;
      for i := 0 to SLAB_PAGES - 1 do MmFrame_Free(phys0 + QWord(i) * 4096);
    end;
  end else begin
    L := PLarge(o^.Owner); pages := L^.Pages;
    if L^.Prev <> 0 then PLarge(L^.Prev)^.Next := L^.Next else LargeHead := L^.Next;
    if L^.Next <> 0 then PLarge(L^.Next)^.Prev := L^.Prev;
    o^.Magic := M_FREE; L^.Magic := 0;
    Frames := Frames - pages;
    phys0 := L^.Phys;
    for i := 0 to Integer(pages) - 1 do MmFrame_Free(phys0 + QWord(i) * 4096);
  end;
  MmPlat_Unlock(Lock);
  if rzOk then Result := KH_OK else Result := KH_E_OVERRUN;
end;

procedure Kheap_Release(p: Pointer);
var r: Integer;
begin
  r := Kheap_Free(p);
  if r = KH_OK then Exit;
  MmPlat_Log('KHEAP: bad free, code ');
  MmPlat_LogHex(QWord(-r));
  MmPlat_Log(' ptr ');
  MmPlat_LogHex(QWord(p));
  MmPlat_Log(#13#10);
end;

function Kheap_SizeOf(p: Pointer): QWord;
var o: PObj; err: Integer;
begin
  MmPlat_Lock(Lock);
  o := Locate(p, err);
  if o = nil then Result := 0 else Result := o^.Size;
  MmPlat_Unlock(Lock);
end;

function Kheap_UseAfterFreeHits: QWord; begin Result := UafHits; end;
function Kheap_LiveCount: QWord; begin Result := Live; end;
function Kheap_LiveBytes: QWord; begin Result := LiveBytes; end;
function Kheap_FramesHeld: QWord; begin Result := Frames; end;

function Kheap_LiveByTag(tag: Cardinal): QWord;
var c: Integer; s: PSlab; i: Cardinal; o: PObj; k: Integer; L: QWord;
begin
  Result := 0;
  MmPlat_Lock(Lock);
  for k := 0 to 1 do
    for c := 0 to NCLASS - 1 do begin
      if k = 0 then s := PSlab(Partial[c]) else s := PSlab(Full[c]);
      while s <> nil do begin
        for i := 0 to s^.NSlots - 1 do begin
          o := PObj(PByte(s) + SLAB_HDR + QWord(i) * s^.SlotSize);
          if (o^.Magic = M_ALLOC) and (o^.Tag = tag) then Inc(Result);
        end;
        s := PSlab(s^.Next);
      end;
    end;
  L := LargeHead;
  while L <> 0 do begin
    o := PObj(PByte(L) + 32);
    if (o^.Magic = M_ALLOC) and (o^.Tag = tag) then Inc(Result);
    L := PLarge(L)^.Next;
  end;
  MmPlat_Unlock(Lock);
end;

function Kheap_CheckInvariants: Cardinal;
var c: Integer; s: PSlab; i, nfree, cnt: Cardinal; o: PObj; k: Integer; L: QWord; live2, bytes2, frames2: QWord; q: PByte; j: Integer; sl: QWord;
begin
  Result := 0; live2 := 0; bytes2 := 0; frames2 := 0;
  MmPlat_Lock(Lock);
  for k := 0 to 1 do
    for c := 0 to NCLASS - 1 do begin
      if k = 0 then s := PSlab(Partial[c]) else s := PSlab(Full[c]);
      while s <> nil do begin
        if (s^.Magic <> M_SLAB) or (s^.Cls <> Cardinal(c)) or (s^.SlotSize <> ClassSize[c]) then begin Inc(Result); Break; end;
        if (k = 0) and (s^.NFree = 0) then Inc(Result);          { đầy mà nằm danh sách còn chỗ }
        if (k = 1) and (s^.NFree <> 0) then Inc(Result);
        if (s^.InFull <> 0) <> (k = 1) then Inc(Result);
        frames2 := frames2 + SLAB_PAGES;
        nfree := 0; sl := s^.FreeHead; cnt := 0;
        while (sl <> 0) and (cnt <= s^.NSlots) do begin            { danh sách rảnh }
          o := PObj(sl);
          if (o^.Magic <> M_FREE) or (o^.Owner <> QWord(s)) then begin Inc(Result); Break; end;
          Inc(nfree); Inc(cnt); sl := o^.Size;
        end;
        if nfree <> s^.NFree then Inc(Result);
        for i := 0 to s^.NSlots - 1 do begin
          o := PObj(PByte(s) + SLAB_HDR + QWord(i) * s^.SlotSize);
          if o^.Magic = M_ALLOC then begin
            Inc(live2); bytes2 := bytes2 + o^.Size;
            if (o^.Owner <> QWord(s)) or (o^.Size + HDR + RZ > s^.SlotSize) then Inc(Result)
            else begin
              q := PByte(o) + HDR;
              for j := 0 to RZ - 1 do if q[o^.Size + QWord(j)] <> RZ_BYTE then begin Inc(Result); Break; end;
            end;
          end else if o^.Magic <> M_FREE then Inc(Result);
        end;
        s := PSlab(s^.Next);
      end;
    end;
  L := LargeHead;
  while L <> 0 do begin
    if PLarge(L)^.Magic <> M_LARGE then begin Inc(Result); Break; end;
    frames2 := frames2 + PLarge(L)^.Pages;
    o := PObj(PByte(L) + 32);
    if (o^.Magic <> M_ALLOC) or (o^.Owner <> L) then Inc(Result)
    else begin
      Inc(live2); bytes2 := bytes2 + o^.Size;
      q := PByte(o) + HDR;
      for j := 0 to RZ - 1 do if q[o^.Size + QWord(j)] <> RZ_BYTE then begin Inc(Result); Break; end;
    end;
    L := PLarge(L)^.Next;
  end;
  if (live2 <> Live) or (bytes2 <> LiveBytes) or (frames2 <> Frames) then Inc(Result);
  MmPlat_Unlock(Lock);
end;

end.
