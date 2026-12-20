{ hv_main: nekkohv. Ảnh riêng (HV.EXE), do bootloader nạp và kiểm chữ ký, chạy TRƯỚC kernel: bootloader gọi HvEntry(0) để hỏi cần
  bao nhiêu trang (0 = không chạy: không bật fw_cfg `opt/nekko_hv` hoặc CPU thiếu VMX/EPT), cấp vùng đó, rồi sau ExitBootServices
  gọi HvEntry(1): HV ảo hoá mọi lõi tại chỗ và trả về TRONG guest, bootloader nhảy tiếp vào kernel như thường. Ảnh và vùng của HV
  bị ẩn khỏi guest bằng EPT. Spec: docs/design/hv.md. Lệch spec còn lại: in COM1 (spec: COM2, kênh lệnh chưa làm). }
unit hv_main;
{$mode objfpc}{$H-}
{$TYPEINFO OFF}
{$M-}
interface
{ Trả True nếu kernel đang chạy làm guest của HV sau khi gọi. Thất bại ở bất kỳ bước nào TRƯỚC khi vào guest = False, kernel chạy trần. }

{ params: mảng QWord. op 0 (hỏi): [0]=RSDP [5]=địa chỉ trampoline lõi phụ (0 = không có) -> trả số trang cần.
  op 1 (vào): [0]=bootInfo [1]=nền ảnh HV [2]=byte ảnh HV [3]=nền vùng [4]=byte vùng [5]=trampoline -> trả 1 nếu đã ảo hoá. }
function HvMain(op: QWord; argp: PQWord): QWord; cdecl; public name 'HvMain';
procedure Hv_HandleExit(frame: PQWord); cdecl; public name 'Hv_HandleExit';
procedure Hv_ApMain(idx: QWord); cdecl; public name 'Hv_ApMain';
procedure Hv_ResumeFailed; cdecl; public name 'Hv_ResumeFailed';
procedure Hv_HostException(vec, err, rip, cs, rfl, rsp: QWord); cdecl; public name 'Hv_HostException';
procedure Hv_VmFailed(field, kind: QWord); cdecl; public name 'Hv_VmFailed';

implementation

uses hv_vmx, hv_ept, hv_trace, hv_acpi;

const
  PAGE = 4096;
  ARENA_PAGES = 5120;            { 20 MiB }
  TRACE_BYTES = 4 * 1024 * 1024;
  EPT_POOL_PAGES = 2048;
  HOST_STACK_PAGES = 16;
  MAX_GIB = 512;

const
  MAX_WATCH = 512;
  THR_READ = 56;               { PrintThreads đọc 7 qword mỗi slot: stride phải >= số byte bị đọc, nếu không slot cuối đọc tràn khỏi vùng đã duyệt }
  HC_BASE = $4E4B0000;            { VMCALL: rax = HC_BASE + op; op 3 = watch(gpa, lo, hi), op 4 = bảng thread(base, stride, count) }
  HC_ANNOTATE = HC_BASE + 1;
  HC_REGION = HC_BASE + 2;
  HC_WATCH = HC_BASE + 3;
  MAX_REGIONS = 512;
  HC_THREADS = HC_BASE + 4;
  MAX_FLIGHT_DUMPS = 4;
  PROC_MTF = QWord(1) shl 27;      { monitor trap flag (bit 27; bit 15 là CR3-load exiting) }

var
  WGpa, WLo, WHi, WOld: array[0..MAX_WATCH - 1] of QWord;
  RKind: array[0..MAX_REGIONS - 1] of Cardinal;
  RBase, RLen: array[0..MAX_REGIONS - 1] of QWord;
  RCount: Integer = 0;
  RNext: Integer = 0;            { mục cũ nhất kế tiếp bị ghi đè khi bảng vùng đầy }
  RDropped: QWord = 0;
  RegLock: Cardinal = 0;
  WCount: Integer = 0;
  MtfOk: Boolean = False;
  WatchOn: Boolean = False;
  ThrBase: QWord = 0;
  ThrStride: QWord = 0;
  ThrCount: QWord = 0;
  FlightDumps: Integer = 0;
  HvViolations: Integer = 0;
  CurProc: QWord = 0;
  PendPage: QWord = QWord($FFFFFFFFFFFFFFFF);
  PendRip: QWord = 0;
  InvDesc: array[0..1] of QWord;
  Active: Boolean = False;
  ArenaBase: QWord = 0;
  ArenaBytes: QWord = 0;
  LastReason: QWord = 0;
  ConLock: Cardinal = 0;         { một lõi in dump mỗi lần: không xen kẽ chữ }
  EptGen: QWord = 0;             { tăng mỗi lần đổi bảng EPT; mỗi lõi tự INVEPT khi thấy khác }
  CoreGen: array[0..63] of QWord;
  IoOn: Boolean = False;
  DebugOn: Boolean = False;     { opt/nekko_hvdebug: bật kênh lệnh COM2 }
  Stopped: Boolean = False;
  CmdLock: Cardinal = 0;
  TotalExits: QWord = 0;
  RxBuf: array[0..79] of Byte;
  RxLen: Integer = 0;

{ ---- ra serial thô (COM1): HV không dùng terminal/khoá của kernel ---- }

var
  Sink: Word = $3F8;            { cổng ra hiện hành: COM1 cho thông báo/dump, COM2 khi đang trả lời lệnh }

var
  PerCore: Boolean = False;      { true sau lần exit đầu tiên: từ đó GS trỏ dữ liệu của lõi, Hv_CoreIdx dùng được }
  CoreSink: array[0..63] of Word;  { cổng ra riêng từng lõi (0 = COM1): một lõi trả lời lệnh COM2 không được kéo chữ của lõi khác sang COM2 }

function CurSink: Word;
var i: QWord;
begin
  if not PerCore then begin CurSink := Sink; Exit; end;
  i := Hv_CoreIdx;
  if (i > 63) or (CoreSink[i] = 0) then CurSink := $3F8 else CurSink := CoreSink[i];
end;

procedure SetSink(port: Word);
var i: QWord;
begin
  if not PerCore then begin Sink := port; Exit; end;
  i := Hv_CoreIdx;
  if i <= 63 then begin if port = $3F8 then CoreSink[i] := 0 else CoreSink[i] := port; end;
end;

procedure Out1(c: Byte);
var n: Cardinal; port: Word;
begin
  port := CurSink;
  n := 0;
  while ((Hv_In8(port + 5) and $20) = 0) and (n < 100000) do Inc(n);   { chờ THR trống, có giới hạn }
  Hv_Out8(port, c);
end;

procedure Out(c: Byte);
begin
  if c = 10 then Out1(13);
  Out1(c);
end;

procedure PutS(s: PChar);
begin
  while s^ <> #0 do begin Out(Ord(s^)); Inc(s); end;
end;

procedure PutHex(v: QWord);
var i: Integer; d: Byte;
begin
  for i := 15 downto 0 do
  begin
    d := (v shr (i * 4)) and $F;
    if d < 10 then Out(48 + d) else Out(55 + d);
  end;
end;

procedure PutByte(v: Byte);
var d: Byte;
begin
  d := v shr 4; if d < 10 then Out(48 + d) else Out(55 + d);
  d := v and 15; if d < 10 then Out(48 + d) else Out(55 + d);
end;

procedure PutKV(k: PChar; v: QWord);
begin
  PutS(k); PutHex(v); PutS(#10);
end;



{ COM2 (0x2F8) 115200 8N1, thăm dò (không ngắt): kênh lệnh của HV, tách khỏi COM1 của kernel. }
procedure InitCom2;
begin
  Hv_Out8($2F8 + 1, 0);
  Hv_Out8($2F8 + 3, $80); Hv_Out8($2F8, 1); Hv_Out8($2F8 + 1, 0);   { divisor 1 = 115200 }
  Hv_Out8($2F8 + 3, 3); Hv_Out8($2F8 + 2, $C7); Hv_Out8($2F8 + 4, 3);
end;

{ ---- fw_cfg: có file `name` không ---- }

function FwCfgHas(name: PChar; nameLen: Integer): Boolean;
var count, i, size: Cardinal; j: Integer; b: Byte; match: Boolean;
begin
  FwCfgHas := False;
  Hv_Out16($510, $19);
  count := (Cardinal(Hv_In8($511)) shl 24) or (Cardinal(Hv_In8($511)) shl 16) or
           (Cardinal(Hv_In8($511)) shl 8) or Cardinal(Hv_In8($511));
  if count > 4096 then Exit;
  for i := 1 to count do
  begin
    size := (Cardinal(Hv_In8($511)) shl 24) or (Cardinal(Hv_In8($511)) shl 16) or
            (Cardinal(Hv_In8($511)) shl 8) or Cardinal(Hv_In8($511));
    Hv_In8($511); Hv_In8($511); Hv_In8($511); Hv_In8($511);   { selector, reserved }
    match := True;
    for j := 0 to 55 do
    begin
      b := Hv_In8($511);
      if j < nameLen then begin if b <> Ord(name[j]) then match := False; end
      else if b <> 0 then match := False;
    end;
    if match then begin FwCfgHas := True; Exit; end;
  end;
end;

{ ---- điều khiển VMX ---- }

function Adjust(msr: Cardinal; want: Cardinal): Cardinal;
var v: QWord; lo, hi: Cardinal;
begin
  v := Hv_ReadMsr(msr);
  lo := Cardinal(v and $FFFFFFFF); hi := Cardinal(v shr 32);
  Adjust := (want or lo) and hi;
end;

procedure W(field, value: QWord);
begin
  if Hv_Vmwrite(field, value) <> 0 then
  begin
    PutS('HV: vmwrite failed field='); PutHex(field); PutS(#10);
    Hv_Halt;
  end;
end;

function Q(field: QWord): QWord;
begin
  Q := Hv_Vmread(field);
end;

{ Một thanh ghi đoạn của guest = đúng như CPU đang có. vmIdx: ES0 CS1 SS2 DS3 FS4 GS5 LDTR6 TR7. }
procedure GuestSeg(vmIdx: Integer; readIdx: Cardinal; gdtBase: QWord);
var sel, lar, lim, ar: Cardinal; base: QWord; d: PByte;
begin
  sel := Hv_ReadSel(readIdx) and $FFFF;
  base := 0; lim := 0; ar := $10000;
  if (sel and $FFFC) <> 0 then
  begin
    lar := Hv_Lar(sel);
    if lar <> $FFFFFFFF then
    begin
      ar := ((lar shr 8) and $FF) or (((lar shr 20) and $F) shl 12);
      lim := Hv_Lsl(sel);
    end;
  end;
  if vmIdx = 4 then base := Hv_ReadMsr(MSR_FS_BASE);
  if vmIdx = 5 then base := Hv_ReadMsr(MSR_GS_BASE);
  if (vmIdx = 7) and ((sel and $FFFC) <> 0) then
  begin
    d := PByte(gdtBase + (sel and $FFF8));
    base := QWord(d[2]) or (QWord(d[3]) shl 8) or (QWord(d[4]) shl 16) or (QWord(d[7]) shl 24) or (QWord(PCardinal(d + 8)^) shl 32);
  end;
  if (vmIdx = 7) and ((sel and $FFFC) = 0) then begin ar := $8B; lim := $67; end;   { TR phải dùng được: giả TSS }
  W(V_GUEST_SEL + vmIdx * 2, sel);
  W(V_G_LIMIT + vmIdx * 2, lim);
  W(V_G_AR + vmIdx * 2, ar);
  W(V_G_BASE + vmIdx * 2, base);
end;

{ ---- dựng bảng trang host (đồng nhất, 2 MiB) ---- }

function BuildHostPt(pages: PQWord; base: QWord; gib: Cardinal): Cardinal;
var pml4, pdpt, pd: PQWord; i, j: Cardinal; n: Cardinal;
begin
  pml4 := pages;
  pdpt := PQWord(PByte(pages) + PAGE);
  for i := 0 to 511 do begin pml4[i] := 0; pdpt[i] := 0; end;
  pml4[0] := (base + PAGE) or 3;
  for i := 0 to gib - 1 do
  begin
    pd := PQWord(PByte(pages) + (2 + QWord(i)) * PAGE);
    pdpt[i] := (base + (2 + QWord(i)) * PAGE) or 3;
    for j := 0 to 511 do pd[j] := ((QWord(i) * 512 + j) * $200000) or $83;
  end;
  n := 2 + gib;
  BuildHostPt := n;
end;

procedure SetIdtGate(idt: PByte; vec: Integer; handler: QWord);
var g: PByte;
begin
  g := idt + vec * 16;
  PWord(g)^ := Word(handler and $FFFF);
  PWord(g + 2)^ := $08;
  g[4] := 0; g[5] := $8E;
  PWord(g + 6)^ := Word((handler shr 16) and $FFFF);
  PCardinal(g + 8)^ := Cardinal(handler shr 32);
  PCardinal(g + 12)^ := 0;
end;

{ ---- watchpoint EPT ---- }

procedure EptFlush;
begin
  InvDesc[0] := 0; InvDesc[1] := 0;
  Hv_Invept(2, @InvDesc);
  { Tăng NGUYÊN TỬ (lock xadd, cũng là rào bộ nhớ: các ghi bảng EPT ở trên đã hiện ra trước khi gen đổi). Inc thường là đọc-rồi-ghi:
    hai lõi cùng sửa EPT có thể làm mất một lần tăng, lõi khác thấy gen không đổi và bỏ sót lần INVEPT (formal/EptGen.lean). }
  Hv_AtomicInc(@EptGen);        { các lõi khác INVEPT ở exit kế tiếp của chúng (xem Hv_HandleExit) }
end;

function GuestReadable(pa, len: QWord): Boolean; forward;

procedure WatchAdd(gpa, lo, hi: QWord);
var i: Integer;
begin
  if not MtfOk then Exit;
  { gpa do guest cung cấp: chỉ RAM thường của guest (không phải vùng HV, không phải MMIO, không ≥ 2^48), 8 byte nằm trọn trong một trang }
  if ((gpa and (PAGE - 1)) > PAGE - 8) or (not GuestReadable(gpa, 8)) then Exit;
  for i := 0 to WCount - 1 do
    if WGpa[i] = gpa then begin WLo[i] := lo; WHi[i] := hi; Exit; end;
  if WCount >= MAX_WATCH then Exit;
  WGpa[WCount] := gpa; WLo[WCount] := lo; WHi[WCount] := hi; WOld[WCount] := PQWord(gpa)^;
  Inc(WCount);
  if Ept_RestrictPerm(gpa and not QWord(PAGE - 1), PAGE, EPT_R or EPT_X) <> EPT_OK then
  begin Dec(WCount); PutS('HV: watch refused (EPT pool exhausted)'#10); Exit; end;
  EptFlush;
end;

function PageWatched(page: QWord): Boolean;
var i: Integer; mask, a: QWord; r: Boolean;
begin
  mask := not QWord($FFF);
  r := False;
  i := 0;
  while i < WCount do
  begin
    a := WGpa[i] and mask;
    if a = page then r := True;
    Inc(i);
  end;
  PageWatched := r;
end;

{ ---- trạng thái dùng chung giữa các lõi (đặt xong trước khi đánh thức lõi phụ, sau đó chỉ đọc) ---- }

const
  MAX_CORES = 64;
  AP_PAGES = 19;                  { vmxon + vmcs + dữ liệu lõi + 16 trang stack host }

var
  GPin, GProc, GProc2, GExit, GEntry: Cardinal;
  GIoBm, GCr0, GCr4, GHostCr3, GGdt, GIdt, GTss, GMsrBm, GEptp: QWord;
  GRev: Cardinal;
  GTrueCtl: Boolean;
  GCr0Fixed0, GCr0Fixed1, GCr4Fixed0, GCr4Fixed1: QWord;
  CoreVmxon, CoreVmcs, CoreData, CoreStackTop: array[0..MAX_CORES - 1] of QWord;
  CoreState: array[0..MAX_CORES - 1] of Cardinal;       { 0 chưa, 1 đang vào VMX, 2 thất bại, 3 đang VMLAUNCH (= thành công nếu không đổi) }
  CoreEntry: array[0..MAX_CORES - 1] of Cardinal;       { điều khiển VM-entry hiện hành của lõi (để đồng bộ bit IA-32e) }
  NCores: Cardinal = 1;
  CoresUp: Cardinal = 1;         { số lõi THỰC SỰ đang chạy dưới HV (NCores chỉ là số đã lên kế hoạch) }
  HvLock: Cardinal = 0;
  TrampBase: QWord = 0;
  Params: PQWord = nil;
  NeedPages: QWord = 0;
  MultiOk: Boolean = False;
  IdList: array[0..MAX_CORES - 1] of Byte;
  NIds: Cardinal = 0;
  BspApic: Byte = 0;

procedure TraceAdd(reason: Word; rip, arg: QWord);
begin
  Hv_SpinAcquire(@HvLock);
  Trace_Add(Hv_Rdtsc, Word(Hv_CoreIdx), reason, rip, arg);
  Hv_SpinRelease(@HvLock);
end;

{ Đọc một mục vòng vết: giữ HvLock đúng lúc sao chép để không thấy mục đang được lõi khác ghi (nửa cũ nửa mới).
  Thử khoá có giới hạn: nếu chính lõi này đang giữ HvLock khi lỗi xảy ra thì vẫn đọc được (có thể thấy mục dở). }
function TraceGetL(k: QWord; var tsc: QWord; var core, reason: Word; var rip, arg: QWord): Boolean;
var n: Cardinal; own: Boolean;
begin
  n := 0; own := False;
  while n < 200000 do
  begin
    if Hv_SpinTry(@HvLock) <> 0 then begin own := True; Break; end;
    Hv_Pause; Inc(n);
  end;
  TraceGetL := Trace_Get(k, tsc, core, reason, rip, arg);
  if own then Hv_SpinRelease(@HvLock);
end;

procedure Delay(cycles: QWord);
var t0: QWord;
begin
  t0 := Hv_Rdtsc;
  while Hv_Rdtsc - t0 < cycles do ;
end;

{ Bật VMX trên lõi đang chạy và vào chế độ VMX root. False nếu thất bại (đã hoàn tác CR4). }
function EnterVmx(vmxon: QWord): Boolean;
var fc, cr0, cr4: QWord;
begin
  EnterVmx := False;
  fc := Hv_ReadMsr(MSR_FEATURE_CONTROL);
  if (fc and 1) = 0 then Hv_WriteMsr(MSR_FEATURE_CONTROL, fc or 5);
  if (Hv_ReadMsr(MSR_FEATURE_CONTROL) and 4) = 0 then Exit;
  cr0 := (Hv_ReadCr0 or GCr0Fixed0) and GCr0Fixed1;
  Hv_WriteCr0(cr0);
  cr4 := (Hv_ReadCr4 or $2000 or GCr4Fixed0) and GCr4Fixed1;
  Hv_WriteCr4(cr4);
  PCardinal(vmxon)^ := GRev;
  if Hv_Vmxon(vmxon) <> 0 then begin Hv_WriteCr4(cr4 and not QWord($2000)); Exit; end;
  EnterVmx := True;
end;

procedure LeaveVmx;
begin
  Hv_Vmxoff;
  Hv_WriteCr4(Hv_ReadCr4 and not QWord($2000));
end;

{ Điều khiển VMCS; AP thêm: không IA-32e lúc vào (guest bắt đầu ở real mode). }
procedure WriteControls(isAp: Boolean; core: Cardinal);
var ent: Cardinal;
begin
  ent := GEntry;
  if isAp then ent := ent and not Cardinal(1 shl 9);
  CoreEntry[core] := ent;
  W(V_PIN, GPin); W(V_PROC, GProc); W(V_PROC2, GProc2); W(V_EXIT_CTL, GExit); W(V_ENTRY_CTL, ent);
  W(V_EXC_BITMAP, (1 shl 13) or (1 shl 14)); W(V_PF_MASK, 4); W(V_PF_MATCH, 4);
  W(V_CR3_COUNT, 0); W(V_EXIT_MSR_ST, 0); W(V_EXIT_MSR_LD, 0); W(V_ENTRY_MSR_LD, 0); W(V_ENTRY_INTINFO, 0);
  W(V_MSR_BITMAP, GMsrBm); W(V_EPTP, GEptp); W(V_LINK, QWord($FFFFFFFFFFFFFFFF));
  W(V_CR0_MASK, 0); W(V_CR0_SHADOW, GCr0);
  if DebugOn or WatchOn then W(V_PREEMPT, 150000);
  if IoOn then begin W(V_IO_A, GIoBm); W(V_IO_B, GIoBm + PAGE); end;
  W(V_CR4_MASK, $2000); W(V_CR4_SHADOW, GCr4 and not QWord($2000));
end;

{ Trạng thái host: stack/GDT/IDT/bảng trang chung, GS base trỏ tới dữ liệu riêng của lõi. }
procedure WriteHost(core: Cardinal);
begin
  W(V_H_CR0, GCr0); W(V_H_CR3, GHostCr3); W(V_H_CR4, GCr4);
  W(V_HOST_CS, $08); W(V_HOST_SS, $10); W(V_HOST_DS, $10); W(V_HOST_ES, $10); W(V_HOST_FS, $10); W(V_HOST_GS, $10);
  W(V_HOST_TR, $18);
  W(V_H_FS_BASE, 0); W(V_H_GS_BASE, CoreData[core]); W(V_H_TR_BASE, GTss);
  W(V_H_GDTR_BASE, GGdt); W(V_H_IDTR_BASE, GIdt);
  W(V_H_SYSENTER_CS, Hv_ReadMsr(MSR_SYSENTER_CS)); W(V_H_SYSENTER_ESP, Hv_ReadMsr(MSR_SYSENTER_ESP));
  W(V_H_SYSENTER_EIP, Hv_ReadMsr(MSR_SYSENTER_EIP));
  W(V_H_EFER, Hv_ReadMsr(MSR_EFER));
end;

{ Trạng thái guest = đúng như CPU đang có (chỉ BSP). }
procedure GuestFromCpu;
var g, idtr: array[0..1] of QWord; gdtBase, gdtLim: QWord;
begin
  Hv_Sgdt(@g); Hv_Sidt(@idtr);
  gdtLim := QWord(PWord(@g)^); gdtBase := PQWord(PByte(@g) + 2)^;
  W(V_G_CR0, GCr0); W(V_G_CR3, Hv_ReadCr3); W(V_G_CR4, GCr4);
  W(V_G_DR7, $400); W(V_G_DEBUGCTL, 0);
  W(V_G_EFER, Hv_ReadMsr(MSR_EFER));
  GuestSeg(0, 3, gdtBase); GuestSeg(1, 0, gdtBase); GuestSeg(2, 1, gdtBase); GuestSeg(3, 2, gdtBase);
  GuestSeg(4, 4, gdtBase); GuestSeg(5, 5, gdtBase); GuestSeg(6, 7, gdtBase); GuestSeg(7, 6, gdtBase);
  W(V_G_GDTR_BASE, gdtBase); W(V_G_GDTR_LIM, gdtLim);
  W(V_G_IDTR_BASE, PQWord(PByte(@idtr) + 2)^); W(V_G_IDTR_LIM, QWord(PWord(@idtr)^));
  W(V_G_SYSENTER_CS, Hv_ReadMsr(MSR_SYSENTER_CS)); W(V_G_SYSENTER_ESP, Hv_ReadMsr(MSR_SYSENTER_ESP));
  W(V_G_SYSENTER_EIP, Hv_ReadMsr(MSR_SYSENTER_EIP));
  W(V_G_INTR, 0); W(V_G_ACTIVITY, 0); W(V_G_PENDING_DBG, 0);
end;

{ Trạng thái guest của lõi phụ sau INIT (activity 3 = chờ SIPI) hoặc sau SIPI (vector <> 0, activity 0): real mode. }
procedure GuestReset(vector: QWord; activity: Cardinal);
var i: Integer; cr0: QWord;
begin
  cr0 := ((GCr0Fixed0 and not QWord($80000001)) or $30) and GCr0Fixed1;
  W(V_G_CR0, cr0); W(V_G_CR3, 0); W(V_G_CR4, (GCr4Fixed0 or $2000) and GCr4Fixed1);
  W(V_G_DR7, $400); W(V_G_DEBUGCTL, 0); W(V_G_EFER, 0);
  for i := 0 to 7 do
  begin
    W(V_GUEST_SEL + i * 2, 0); W(V_G_LIMIT + i * 2, $FFFF); W(V_G_BASE + i * 2, 0);
    W(V_G_AR + i * 2, $93);
  end;
  W(V_GUEST_SEL + 2, vector shl 8); W(V_G_BASE + 2, vector shl 12); W(V_G_AR + 2, $9B);     { CS }
  W(V_G_AR + 6 * 2, $10000);                                                                  { LDTR không dùng }
  W(V_G_AR + 7 * 2, $8B);                                                                     { TR }
  W(V_G_GDTR_BASE, 0); W(V_G_GDTR_LIM, $FFFF); W(V_G_IDTR_BASE, 0); W(V_G_IDTR_LIM, $FFFF);
  W(V_G_RIP, 0); W(V_G_RSP, 0); W(V_G_RFLAGS, 2);
  W(V_G_SYSENTER_CS, 0); W(V_G_SYSENTER_ESP, 0); W(V_G_SYSENTER_EIP, 0);
  W(V_G_INTR, 0); W(V_G_ACTIVITY, activity); W(V_G_PENDING_DBG, 0);
end;

{ Lõi phụ: đến từ trampoline ở chế độ 64-bit với stack host riêng. Vào VMX, dựng VMCS và thành guest chờ SIPI. }
procedure Hv_ApMain(idx: QWord); cdecl;
var r: Cardinal;
begin
  CoreState[idx] := 1;
  if not EnterVmx(CoreVmxon[idx]) then begin CoreState[idx] := 2; Hv_Halt; end;
  PCardinal(CoreVmcs[idx])^ := GRev;
  if (Hv_Vmclear(CoreVmcs[idx]) <> 0) or (Hv_Vmptrld(CoreVmcs[idx]) <> 0) then begin CoreState[idx] := 2; Hv_Halt; end;
  WriteControls(True, idx);
  WriteHost(idx);
  GuestReset(0, 3);
  CoreState[idx] := 3;                       { đang VMLAUNCH: thành công thì không bao giờ quay lại đây }
  r := Hv_ApLaunch(CoreStackTop[idx]);
  { chỉ tới đây nếu VMLAUNCH thất bại }
  PutS('HV: AP VMLAUNCH failed, error '); PutHex(Q(V_INSTR_ERR)); PutS(#10);
  CoreState[idx] := 2;
  Hv_Halt;
end;

procedure IcrSend(apic: Byte; lo: Cardinal);
var base, t0: QWord;
begin
  base := Hv_ReadMsr($1B) and $FFFFF000;
  Hv_Mmio32W(base + $310, Cardinal(apic) shl 24);
  Hv_Mmio32W(base + $300, lo);
  t0 := Hv_Rdtsc;
  while ((Hv_Mmio32R(base + $300) and $1000) <> 0) and (Hv_Rdtsc - t0 < 200000000) do ;
end;

{ Đánh thức từng lõi phụ vào trampoline của HV; mỗi lõi vào VMX rồi chờ SIPI của guest. Trả số lõi vào được. }
function WakeAps(ids: PByte; nIds: Cardinal; bspApic: Byte; hostPt: QWord): Cardinal;
var saved, t0: QWord; i, idx: Cardinal; blob: PByte; blen: QWord; up: Cardinal;
begin
  up := 0; idx := 1;
  blob := PByte(Hv_TrampPtr); blen := Hv_TrampLen;
  saved := Hv_ReadCr3;
  Hv_WriteCr3(hostPt);                      { bảng host ánh xạ APIC (UC) và mọi RAM }
  for i := 0 to blen - 1 do PByte(TrampBase)[i] := blob[i];
  for i := 0 to nIds - 1 do
  begin
    if ids[i] = bspApic then Continue;
    if idx >= NCores then Break;
    PQWord(TrampBase + $F00)^ := hostPt;
    PQWord(TrampBase + $F08)^ := QWord(@Hv_ApMain);
    PQWord(TrampBase + $F10)^ := CoreStackTop[idx];
    PQWord(TrampBase + $F18)^ := idx;
    PCardinal(TrampBase + $F20)^ := 0;
    PByte(TrampBase + $F28)^ := ids[i];     { hộp thư này dành cho lõi có APIC ID này: lõi khác (tới muộn) tự dừng }
    CoreState[idx] := 0;
    IcrSend(ids[i], $4500);                 { INIT }
    Delay(30000000);
    IcrSend(ids[i], $4600 or (TrampBase shr 12));   { một SIPI: lần hai sẽ thành SIPI-exit của lõi đã vào guest }
    t0 := Hv_Rdtsc;
    while (PCardinal(TrampBase + $F20)^ = 0) and (Hv_Rdtsc - t0 < 400000000) do ;
    t0 := Hv_Rdtsc;
    while (CoreState[idx] < 3) and (CoreState[idx] <> 2) and (Hv_Rdtsc - t0 < 400000000) do ;
    Delay(20000000);                        { VMLAUNCH hỏng thì lõi tự đổi sang 2 gần như ngay }
    if CoreState[idx] = 3 then begin Inc(up); Inc(idx); end
    else
    begin
      PutS('HV: AP did not reach VMX, apic id '); PutHex(ids[i]); PutS(#10);
      { 2 = lõi tự báo hỏng rồi dừng hẳn (không bao giờ chạy lại): dùng lại chỉ số được.
        Khác 2 = hết giờ chờ: lõi đó có thể vẫn đang tới, nên BỎ HẲN chỉ số này (stack/VMCS/dữ liệu lõi của nó) thay vì giao cho lõi khác. }
      if CoreState[idx] <> 2 then Inc(idx);
    end;
  end;
  { các lõi đã đi hết: xoá trampoline và hộp thư (có CR3/stack của HV), để guest không đọc được }
  for i := 0 to 2 * PAGE - 1 do PByte(TrampBase)[i] := 0;
  { lõi tới quá muộn chạy vào đây: dừng ngay (cli; hlt; jmp $-3) thay vì chạy các số không }
  PByte(TrampBase)[0] := $FA; PByte(TrampBase)[1] := $F4; PByte(TrampBase)[2] := $EB; PByte(TrampBase)[3] := $FD;
  Hv_WriteCr3(saved);
  WakeAps := up;
end;

var PINWANT: Cardinal = 0; PROCWANT: Cardinal = 0;

{ Hỏi: máy này chạy được HV không, và cần bao nhiêu trang. Chỉ ghi nhận, chưa đổi trạng thái CPU. }
function Plan(rsdp: QWord): QWord;
var cpu: array[0..3] of Cardinal; basic, fc, ept: QWord; skipped: Cardinal;
begin
  Plan := 0;
  if not FwCfgHas('opt/nekko_hv', 12) then Exit;
  PutS('HV: enabled by fw_cfg, probing VT-x'#10);
  Hv_Cpuid(1, 0, @cpu);
  if (cpu[2] and (1 shl 5)) = 0 then begin PutS('HV: CPU has no VMX, running bare'#10); Exit; end;
  fc := Hv_ReadMsr(MSR_FEATURE_CONTROL);
  if (fc and 1) = 0 then
  begin
    Hv_WriteMsr(MSR_FEATURE_CONTROL, fc or 5);
    fc := Hv_ReadMsr(MSR_FEATURE_CONTROL);
  end;
  if (fc and 4) = 0 then begin PutS('HV: VMX disabled by firmware lock, running bare'#10); Exit; end;
  basic := Hv_ReadMsr(MSR_VMX_BASIC);
  GTrueCtl := (basic and (QWord(1) shl 55)) <> 0;
  GRev := Cardinal(basic and $7FFFFFFF);
  ept := Hv_ReadMsr(MSR_EPT_CAP);
  if ((ept and (1 shl 6)) = 0) or ((ept and (1 shl 14)) = 0) or ((ept and (1 shl 16)) = 0) then
  begin PutS('HV: EPT (4-level, WB, 2MiB) not supported, running bare'#10); Exit; end;
  GCr0Fixed0 := Hv_ReadMsr(MSR_CR0_FIXED0); GCr0Fixed1 := Hv_ReadMsr(MSR_CR0_FIXED1);
  GCr4Fixed0 := Hv_ReadMsr(MSR_CR4_FIXED0); GCr4Fixed1 := Hv_ReadMsr(MSR_CR4_FIXED1);
  WatchOn := FwCfgHas('opt/nekko_hvwatch', 17);
  DebugOn := FwCfgHas('opt/nekko_hvdebug', 17);
  BspApic := Byte(cpu[1] shr 24);

  NIds := 0; skipped := 0; MultiOk := False;
  if (not WatchOn) and (TrampBase <> 0) then
  begin
    NIds := Acpi_CpuApicIds(rsdp, @IdList, MAX_CORES, skipped);
    MultiOk := (NIds > 1) and (skipped = 0) and ((Hv_ReadMsr($1B) and (1 shl 10)) = 0);   { xAPIC, mọi id <= 254 }
  end;
  NCores := 1;
  if MultiOk then NCores := NIds;
  PutS('HV: cores to virtualize = '); PutHex(NCores); PutS(#10);
  Plan := ARENA_PAGES + QWord(AP_PAGES) * (NCores - 1);
end;

function Enter: Boolean;
var
  bootInfo, ept: QWord;
  mapPtr: PByte; mapSize, descSize: QWord;
  i, n: QWord;
  maxTop, top, start, np: QWord;
  gib: Cardinal;
  typ: Cardinal;
  off: QWord;
  vmxon, vmcs, msrbm, gdt, idt, tss, stack, hostPt, traceMem, eptPool, cdata: QWord;
  hostGdt: PQWord;
  desc: PByte;
  r, up, k: Cardinal;
  proc2want: Cardinal;
  multi: Boolean;
  iobm: QWord;
begin
  Enter := False;
  bootInfo := Params[0];
  ArenaBase := Params[3]; ArenaBytes := Params[4];
  mapPtr := PByte(PQWord(bootInfo + 32)^); mapSize := PQWord(bootInfo + 40)^; descSize := PQWord(bootInfo + 48)^;
  multi := MultiOk;
  if ArenaBase + ArenaBytes > QWord($100000000) then multi := False;   { trampoline chỉ nạp được CR3 32 bit }
  if (not multi) and (NCores > 1) then NCores := 1;

  { vùng của HV phải là bộ nhớ sạch }
  for i := 0 to ArenaBytes div 8 - 1 do PQWord(ArenaBase)[i] := 0;

  maxTop := 0;
  n := mapSize div descSize;
  for i := 0 to n - 1 do
  begin
    desc := mapPtr + i * descSize;
    start := PQWord(desc + 8)^; np := PQWord(desc + 24)^;
    top := start + np * PAGE;
    if top > maxTop then maxTop := top;
  end;
  if maxTop > QWord(MAX_GIB) * $40000000 then maxTop := QWord(MAX_GIB) * $40000000;
  gib := Cardinal((maxTop + $3FFFFFFF) shr 30);
  if gib = 0 then gib := 1;
  if gib < 4 then gib := 4;               { bảng host phải phủ cả vùng APIC (dưới 4 GiB) }

  PutS('HV: arena base '); PutHex(ArenaBase); PutS(' bytes '); PutHex(ArenaBytes); PutS(#10);
  off := 0;
  vmxon := ArenaBase + off; off := off + PAGE;
  vmcs := ArenaBase + off; off := off + PAGE;
  msrbm := ArenaBase + off; off := off + PAGE;
  iobm := ArenaBase + off; off := off + 2 * PAGE;
  gdt := ArenaBase + off; off := off + PAGE;
  idt := ArenaBase + off; off := off + PAGE;
  tss := ArenaBase + off; off := off + PAGE;
  cdata := ArenaBase + off; off := off + PAGE;
  stack := ArenaBase + off; off := off + QWord(HOST_STACK_PAGES) * PAGE;
  hostPt := ArenaBase + off; off := off + (2 + QWord(gib)) * PAGE;
  traceMem := ArenaBase + off; off := off + TRACE_BYTES;
  eptPool := ArenaBase + off; off := off + QWord(EPT_POOL_PAGES) * PAGE;
  CoreVmxon[0] := vmxon; CoreVmcs[0] := vmcs; CoreData[0] := cdata; CoreStackTop[0] := stack + QWord(HOST_STACK_PAGES) * PAGE - 64;
  PQWord(cdata)^ := 0;
  for k := 1 to NCores - 1 do
  begin
    CoreVmxon[k] := ArenaBase + off; off := off + PAGE;
    CoreVmcs[k] := ArenaBase + off; off := off + PAGE;
    CoreData[k] := ArenaBase + off; off := off + PAGE;
    PQWord(CoreData[k])^ := k;
    off := off + QWord(HOST_STACK_PAGES) * PAGE;
    CoreStackTop[k] := ArenaBase + off - 64;
  end;
  if off > ArenaBytes then begin PutS('HV: arena too small'#10); Exit; end;

  Trace_Init(Pointer(traceMem), TRACE_BYTES);
  BuildHostPt(PQWord(hostPt), hostPt, gib);
  { Trang 2 MiB không thuộc RAM (APIC, MMIO PCI...) phải không-cache (PCD|PWT), nếu không ghi thanh ghi thiết bị bằng bảng host là sai trên máy thật. }
  for i := 0 to QWord(gib) * 512 - 1 do
  begin
    typ := 0;
    start := i * $200000;
    for k := 0 to n - 1 do
    begin
      desc := mapPtr + k * descSize;
      if ((PCardinal(desc)^ >= 1) and (PCardinal(desc)^ <= 7)) or (PCardinal(desc)^ = 9) or (PCardinal(desc)^ = 10) then
        if (PQWord(desc + 8)^ < start + $200000) and (PQWord(desc + 8)^ + PQWord(desc + 24)^ * PAGE > start) then typ := 1;
    end;
    if typ = 0 then
      PQWord(hostPt + (2 + i div 512) * PAGE)[i mod 512] := PQWord(hostPt + (2 + i div 512) * PAGE)[i mod 512] or $18;
  end;

  hostGdt := PQWord(gdt);
  hostGdt[0] := 0;
  hostGdt[1] := QWord($00AF9B000000FFFF);
  hostGdt[2] := QWord($00CF93000000FFFF);
  hostGdt[3] := (QWord($67)) or ((tss and $FFFFFF) shl 16) or (QWord($8B) shl 40) or (((tss shr 24) and $FF) shl 56);
  hostGdt[4] := tss shr 32;
  for i := 0 to 255 do SetIdtGate(PByte(idt), Integer(i), Hv_HostStubBase + i * 16);

  { EPT }
  Ept_Init(Pointer(eptPool), eptPool, EPT_POOL_PAGES);
  if Ept_MapRange(0, QWord(MAX_GIB) * $40000000, EPT_RWX, EPT_MT_UC) <> EPT_OK then
  begin PutS('HV: EPT pool exhausted (base)'#10); Exit; end;
  for i := 0 to n - 1 do
  begin
    desc := mapPtr + i * descSize;
    typ := PCardinal(desc)^;
    if ((typ >= 1) and (typ <= 7)) or (typ = 9) or (typ = 10) then
    begin
      start := PQWord(desc + 8)^; np := PQWord(desc + 24)^;
      if (start + np * PAGE <= QWord(MAX_GIB) * $40000000) and (np > 0) then
        if Ept_MapRange(start, np * PAGE, EPT_RWX, EPT_MT_WB) <> EPT_OK then
        begin PutS('HV: EPT pool exhausted (ram)'#10); Exit; end;
    end;
  end;
  { Việc ẩn vùng HV là ranh giới an ninh: thất bại (căn lề, bể cạn) thì KHÔNG chạy, chứ không để lộ vùng cho guest. }
  if Ept_SetPerm(ArenaBase, ArenaBytes, 0) <> EPT_OK then begin PutS('HV: cannot hide the arena from the guest'#10); Exit; end;
  if Ept_SetPerm(Params[1], Params[2], 0) <> EPT_OK then begin PutS('HV: cannot hide the HV image from the guest'#10); Exit; end;
  GIoBm := iobm;
  GEptp := Ept_Pointer; GMsrBm := msrbm; GHostCr3 := hostPt; GGdt := gdt; GIdt := idt; GTss := tss;

  { điều khiển (tính một lần, dùng cho mọi lõi) }
  if DebugOn or WatchOn then PINWANT := 1 shl 6;
  if DebugOn then PROCWANT := 1 shl 25;                 { bitmap I/O: giấu COM2 khỏi guest }
  GCr0 := (Hv_ReadCr0 or GCr0Fixed0) and GCr0Fixed1;
  GCr4 := (Hv_ReadCr4 or $2000 or GCr4Fixed0) and GCr4Fixed1;
  proc2want := (1 shl 1) or (1 shl 3) or (1 shl 12) or (1 shl 20);
  if multi then proc2want := proc2want or (1 shl 7);             { unrestricted guest: lõi phụ bắt đầu ở real mode }
  if GTrueCtl then begin GPin := Adjust(MSR_TRUE_PIN, PINWANT); GProc := Adjust(MSR_TRUE_PROC, (1 shl 15) or (1 shl 28) or (1 shl 31) or PROCWANT); end
  else begin GPin := Adjust(MSR_PIN, PINWANT); GProc := Adjust(MSR_PROC, (1 shl 15) or (1 shl 28) or (1 shl 31) or PROCWANT); end;
  GProc2 := Adjust(MSR_PROC2, proc2want);
  if GTrueCtl then begin
    GExit := Adjust(MSR_TRUE_EXIT, (1 shl 9) or (1 shl 20) or (1 shl 21));
    GEntry := Adjust(MSR_TRUE_ENTRY, (1 shl 9) or (1 shl 15));
  end else begin
    GExit := Adjust(MSR_EXIT, (1 shl 9) or (1 shl 20) or (1 shl 21));
    GEntry := Adjust(MSR_ENTRY, (1 shl 9) or (1 shl 15));
  end;
  if (DebugOn or WatchOn) and ((GPin and (1 shl 6)) = 0) then
  begin
    PutS('HV: no preemption timer, debug channel and watchpoints disabled'#10); DebugOn := False; WatchOn := False; MtfOk := False;
  end;
  if DebugOn and ((GProc and (1 shl 25)) = 0) then begin PutS('HV: no I/O bitmaps, debug channel disabled'#10); DebugOn := False; end;
  if DebugOn then
  begin
    InitCom2;
    for k := 0 to 7 do PByte(iobm)[($2F8 + k) shr 3] := PByte(iobm)[($2F8 + k) shr 3] or (1 shl (($2F8 + k) and 7));
    IoOn := True;
  end;
  ept := Hv_ReadMsr(MSR_PROC);
  MtfOk := WatchOn and (((GProc and PROC_MTF) <> 0) or (((ept shr 32) and PROC_MTF) <> 0));
  CurProc := GProc;
  if ((GProc2 and 2) = 0) or ((GProc and (1 shl 31)) = 0) or (multi and ((GProc2 and (1 shl 7)) = 0)) then
  begin
    if multi and ((GProc2 and (1 shl 7)) = 0) then begin PutS('HV: no unrestricted guest, virtualizing the boot core only'#10); multi := False; NCores := 1; end
    else begin PutS('HV: required controls unavailable, running bare'#10); Exit; end;
  end;

  { đánh thức các lõi phụ trước khi BSP vào guest (BSP còn ở chế độ thường nên chạm APIC trực tiếp được) }
  if multi then
  begin
    up := WakeAps(@IdList, NIds, BspApic, hostPt);
    CoresUp := up + 1;
    PutS('HV: application processors under HV = '); PutHex(up); PutS(#10);
  end;

  { BSP }
  if not EnterVmx(vmxon) then begin PutS('HV: VMXON failed, running bare'#10); Exit; end;
  PCardinal(vmcs)^ := GRev;
  if (Hv_Vmclear(vmcs) <> 0) or (Hv_Vmptrld(vmcs) <> 0) then
  begin PutS('HV: VMCS load failed'#10); LeaveVmx; Exit; end;
  WriteControls(False, 0);
  WriteHost(0);
  GuestFromCpu;

  PutS('HV: launching, kernel becomes the guest'#10);
  Active := True;
  r := Hv_Launch(CoreStackTop[0], PQWord(Hv_EntryRsp)^, Hv_EntryRsp + 8);   { guest = bootloader, ngay sau lệnh gọi HvEntry }
  if r <> 0 then
  begin
    PutS('HV: VMLAUNCH failed, VM-instruction error '); PutHex(Q(V_INSTR_ERR)); PutS(#10);
    Active := False;
    LeaveVmx;
    Exit;
  end;
  Enter := True;
end;

function HvMain(op: QWord; argp: PQWord): QWord; cdecl;
begin
  HvMain := 0;
  Params := argp;
  if op = 0 then
  begin
    TrampBase := argp[5];
    NeedPages := Plan(argp[0]);
    HvMain := NeedPages;
  end
  else if (op = 1) and (NeedPages <> 0) then
  begin
    if Enter then HvMain := 1;
  end;
end;

{ ---- xử lý VM-exit ---- }



const
  REGMAP: array[0..15] of Integer = (0, 1, 2, 3, -1, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14);

{ Hộp đen: trạng thái guest, 48 lần chuyển CR3/ngoại lệ gần nhất, và 64 byte đầu của mọi ô thread đang sống. }
{ Bộ nhớ vật lý của guest có được đọc không: không phải ảnh hay vùng của HV. }
function GuestReadable(pa, len: QWord): Boolean;
var pg: QWord; perm, mt: Byte;
begin
  GuestReadable := False;
  if (len = 0) or (pa + len < pa) then Exit;
  if ((pa < ArenaBase + ArenaBytes) and (pa + len > ArenaBase)) or ((pa < Params[1] + Params[2]) and (pa + len > Params[1])) then Exit;
  pg := pa and not QWord(PAGE - 1);
  while pg < pa + len do
  begin
    { chỉ RAM thường (WB, đọc được): không đọc thanh ghi thiết bị (đọc có thể có tác dụng phụ) }
    if (not Ept_Query(pg, perm, mt)) or ((perm and EPT_R) = 0) or (mt <> EPT_MT_WB) then Exit;
    pg := pg + PAGE;
  end;
  GuestReadable := True;
end;

{ Vùng do kernel khai (hypercall 2): kind 1 = ngăn xếp kernel. Chỉ để HV giải thích địa chỉ; có thể cũ nếu ngăn xếp đã được trả. }
procedure RegionAdd(kind, base, len: QWord);
var i: Integer;
begin
  if (len = 0) or (kind = 0) or (not GuestReadable(base, len)) then Exit;
  Hv_SpinAcquire(@RegLock);
  for i := 0 to RCount - 1 do
    if RBase[i] = base then begin RKind[i] := Cardinal(kind); RLen[i] := len; Hv_SpinRelease(@RegLock); Exit; end;
  if RCount < MAX_REGIONS then
  begin
    i := RCount; Inc(RCount);
  end
  else
  begin
    i := RNext; RNext := (RNext + 1) mod MAX_REGIONS;      { bảng đầy: ghi đè mục cũ nhất (có thể là ngăn xếp đã trả) }
    Inc(RDropped);
  end;
  RKind[i] := Cardinal(kind); RBase[i] := base; RLen[i] := len;
  Hv_SpinRelease(@RegLock);
end;

{ Chụp một mục dưới RegLock: RBase/RLen/RKind luôn thuộc cùng một mục dù lõi khác đang ghi đè. In thì làm ngoài khoá. }
function RegSnap(i: Integer; var kind: Cardinal; var base, len: QWord): Boolean;
begin
  Hv_SpinAcquire(@RegLock);
  RegSnap := (i >= 0) and (i < RCount);
  if RegSnap then begin kind := RKind[i]; base := RBase[i]; len := RLen[i]; end;
  Hv_SpinRelease(@RegLock);
end;

procedure PrintClass(label_: PChar; addr: QWord);
var i: Integer; kind: Cardinal; base, len: QWord;
begin
  PutS(label_); PutHex(addr);
  i := 0;
  while RegSnap(i, kind, base, len) do
  begin
    if (addr >= base) and (addr - base < len) then
    begin
      PutS('  in region #'); PutHex(i); PutS(' kind '); PutHex(kind);
      if kind = 1 then PutS(' (kernel stack)');
      PutS(' ['); PutHex(base); Out(32); PutHex(len); PutS(']');
      Break;
    end;
    Inc(i);
  end;
  PutS(#10);
end;

{ Ghi chú của kernel (hypercall 1): đọc tối đa 32 byte từ ptr (ánh xạ đồng nhất), ghi vào vòng vết theo khúc 8 byte. }
procedure Annotate(ptr, len: QWord);
var i: Integer; chunk: QWord; j: QWord; b: Byte; n: Integer; rip0: QWord;
begin
  if (len = 0) or (len > 32) or (not GuestReadable(ptr, len)) then Exit;
  n := Integer((len + 7) div 8);
  rip0 := Q(V_G_RIP);
  Hv_SpinAcquire(@HvLock);                  { một lời nhắn = một khối liền, các lõi không chen nhau }
  { ghi từ khúc cuối về khúc đầu: danh sách "mới nhất trước" đọc ra đúng thứ tự chữ }
  for i := n - 1 downto 0 do
  begin
    chunk := 0;
    for j := 0 to 7 do
    begin
      b := 0;
      if QWord(i) * 8 + j < len then b := PByte(ptr)[QWord(i) * 8 + j];
      chunk := chunk or (QWord(b) shl (8 * j));
    end;
    Trace_Add(Hv_Rdtsc, Word(Hv_CoreIdx), $3000, rip0, chunk);
  end;
  Hv_SpinRelease(@HvLock);
end;

procedure PrintThreads;
var j: QWord; i: Cardinal; p: PQWord;
begin
  PutKV('thread table @ ', ThrBase); PutKV('stride        ', ThrStride); PutKV('slots         ', ThrCount);
  if (ThrBase = 0) or (ThrStride < THR_READ) or (ThrStride > 4096) or (ThrCount > 4096) then Exit;   { ≤ 16 MiB: tích không tràn }
  if not GuestReadable(ThrBase, ThrStride * ThrCount) then begin PutS('table inside HV memory?!'#10); Exit; end;
  PutS('slot: Rsp active.. q2 q3 q4 q5=KStackTop q6=AddrSpace'#10);
  for j := 0 to ThrCount - 1 do
  begin
    p := PQWord(ThrBase + j * ThrStride);
    if PByte(p)[8] <> 0 then
    begin
      PutHex(j); PutS(': ');
      for i := 0 to 6 do begin PutHex(p[i]); Out(32); end;
      PutS(#10);
    end;
  end;
end;


{ Dịch địa chỉ ảo của guest bằng CR3 hiện tại (4 tầng). verbose: in từng tầng. Không tin gì trong bảng: mọi bảng phải nằm ngoài vùng HV. }
function TranslateVa(va: QWord; var pa: QWord; verbose: Boolean): Boolean;
var e, tbl: QWord; sh: Integer; lvl: Integer;
begin
  TranslateVa := False;
  tbl := Q(V_G_CR3) and $FFFFFFFFFFFFF000;
  for lvl := 4 downto 1 do
  begin
    sh := 12 + 9 * (lvl - 1);
    if (not GuestReadable(tbl, 4096)) or (tbl >= QWord(MAX_GIB) * $40000000) then
    begin if verbose then PutS('table outside guest RAM or in HV memory'#10); Exit; end;
    e := PQWord(tbl + ((va shr sh) and $1FF) * 8)^;
    if verbose then begin PutS('L'); PutHex(lvl); Out(32); PutHex(e); PutS(#10); end;
    if (e and 1) = 0 then begin if verbose then PutS('not present'#10); Exit; end;
    if (lvl = 1) or ((lvl <= 3) and ((e and $80) <> 0)) then
    begin
      pa := (e and $FFFFFFFFFF000 and not ((QWord(1) shl sh) - 1)) or (va and ((QWord(1) shl sh) - 1));
      TranslateVa := True;
      Exit;
    end;
    tbl := e and $FFFFFFFFFF000;
  end;
end;

{ In `len` byte bắt đầu ở địa chỉ ẢO của guest (len <= 256), bỏ qua trang không dịch được/bị cấm. }
procedure PrintGuestBytes(label_: PChar; va, len: QWord);
var i: QWord; pa: QWord;
begin
  PutS(label_); PutHex(va); PutS(':'#10);
  for i := 0 to len - 1 do
  begin
    if (i and 15) = 0 then begin if i <> 0 then PutS(#10); PutHex(va + i); PutS(': '); end;
    if TranslateVa(va + i, pa, False) and GuestReadable(pa, 1) then PutByte(PByte(pa)^) else PutS('??');
    Out(32);
  end;
  PutS(#10);
end;

{ Toàn bộ trạng thái guest của lõi đang xử lý exit: thanh ghi, đoạn, điều khiển, và RIP/RSP rơi vào vùng nào. }
procedure PrintRegs(frame: PQWord);
var i: Integer;
begin
  PutKV('core         : ', Hv_CoreIdx);
  PutKV('exit reason  : ', Q(V_EXIT_REASON)); PutKV('qualification: ', Q(V_QUAL));
  PutKV('guest phys   : ', Q(V_GPA)); PutKV('intr info    : ', Q(V_EXIT_INTINFO));
  PutKV('idt-vectoring: ', Q(V_IDT_VEC)); PutKV('instr length : ', Q(V_EXIT_ILEN));
  PrintClass('guest RIP    : ', Q(V_G_RIP)); PrintClass('guest RSP    : ', Q(V_G_RSP));
  PutKV('guest RFLAGS : ', Q(V_G_RFLAGS));
  PutKV('guest CR0    : ', Q(V_G_CR0)); PutKV('guest CR3    : ', Q(V_G_CR3)); PutKV('guest CR4    : ', Q(V_G_CR4));
  PutKV('guest EFER   : ', Q(V_G_EFER)); PutKV('instr error  : ', Q(V_INSTR_ERR));
  PutS('segments (sel base limit ar): CS ES SS DS FS GS'#10);
  for i := 0 to 5 do
  begin
    PutHex(Q(V_GUEST_SEL + QWord(i) * 2)); Out(32); PutHex(Q(V_G_BASE + QWord(i) * 2)); Out(32);
    PutHex(Q(V_G_LIMIT + QWord(i) * 2)); Out(32); PutHex(Q(V_G_AR + QWord(i) * 2)); PutS(#10);
  end;
  PutKV('GDTR base    : ', Q(V_G_GDTR_BASE)); PutKV('GDTR limit   : ', Q(V_G_GDTR_LIM));
  PutKV('IDTR base    : ', Q(V_G_IDTR_BASE)); PutKV('IDTR limit   : ', Q(V_G_IDTR_LIM));
  PutKV('RAX          : ', frame[0]); PutKV('RCX          : ', frame[1]); PutKV('RDX          : ', frame[2]);
  PutKV('RBX          : ', frame[3]); PutKV('RBP          : ', frame[4]); PutKV('RSI          : ', frame[5]);
  PutKV('RDI          : ', frame[6]); PutKV('R8           : ', frame[7]); PutKV('R9           : ', frame[8]);
  PutKV('R10          : ', frame[9]); PutKV('R11          : ', frame[10]); PutKV('R12          : ', frame[11]);
  PutKV('R13          : ', frame[12]); PutKV('R14          : ', frame[13]); PutKV('R15          : ', frame[14]);
end;

{ Chung cho mọi lỗi không phục hồi được: dừng lõi này (giữ khoá màn hình để lõi khác không xen chữ). }
procedure DumpAndHalt(frame: PQWord; why: PChar);
var i: Cardinal; tsc, rip, arg: QWord; core, reason: Word;
begin
  Hv_SpinAcquire(@ConLock);                  { không bao giờ nhả: lõi này dừng hẳn }
  SetSink($3F8);
  PutS(#10'=== HV: '); PutS(why); PutS(' ==='#10);
  PrintRegs(frame);
  PutS('last exits (newest first): reason rip arg'#10);
  for i := 0 to 15 do
    if TraceGetL(i, tsc, core, reason, rip, arg) then
    begin PutHex(reason); Out(32); PutHex(rip); Out(32); PutHex(arg); PutS(#10); end;
  PutKV('total exits  : ', Trace_Count);
  PrintGuestBytes('code at RIP', Q(V_G_RIP), 64);
  PrintGuestBytes('stack at RSP', Q(V_G_RSP), 128);
  Hv_Halt;
end;

procedure FlightDump(frame: PQWord; title: PChar; vec: QWord);
var i: Cardinal; tsc, rip, arg: QWord; core, reason: Word;
begin
  Hv_SpinAcquire(@ConLock);
  SetSink($3F8);
  PutS(#10'=== HV flight dump: '); PutS(title); PutS(' ==='#10);
  PutKV('vector       : ', vec);
  PutKV('fault addr   : ', Q(V_QUAL));
  PutKV('error code   : ', Q(V_EXIT_INTERR));
  PrintRegs(frame);
  PutS('last events (newest first): reason rip arg tsc   [28 = mov to CR3, 2000+n = exception n]'#10);
  for i := 0 to 47 do
    if TraceGetL(i, tsc, core, reason, rip, arg) then
    begin PutHex(reason); Out(32); PutHex(rip); Out(32); PutHex(arg); Out(32); PutHex(tsc); PutS(#10); end;
  PrintThreads;
  PrintGuestBytes('code at RIP', Q(V_G_RIP), 64);
  PrintGuestBytes('stack at RSP', Q(V_G_RSP), 128);
  Hv_SpinRelease(@ConLock);
end;

procedure Skip(len: QWord);
begin
  W(V_G_RIP, Q(V_G_RIP) + Q(V_EXIT_ILEN));
end;


{ ---- kênh lệnh COM2 (chỉ khi có opt/nekko_hvdebug) ---- }

function HexVal(c: Byte): Integer;
begin
  HexVal := -1;
  if (c >= 48) and (c <= 57) then HexVal := c - 48
  else if (c >= 97) and (c <= 102) then HexVal := c - 87
  else if (c >= 65) and (c <= 70) then HexVal := c - 55;
end;

{ Đọc một số hex (có thể có tiền tố 0x) từ line[pos..]; bỏ khoảng trắng. False nếu không có số. }
function ParseHex(var pos: Integer; var v: QWord): Boolean;
var d: Integer; any: Boolean;
begin
  v := 0; any := False;
  while (pos < RxLen) and (RxBuf[pos] = 32) do Inc(pos);
  if (pos + 1 < RxLen) and (RxBuf[pos] = 48) and ((RxBuf[pos + 1] or 32) = 120) then Inc(pos, 2);
  while pos < RxLen do
  begin
    d := HexVal(RxBuf[pos]);
    if d < 0 then Break;
    v := (v shl 4) or QWord(d); any := True; Inc(pos);
  end;
  ParseHex := any;
end;

function IsCmd(const w: PChar): Boolean;
var i: Integer;
begin
  i := 0;
  while (w[i] <> #0) and (i < RxLen) and (RxBuf[i] = Ord(w[i])) do Inc(i);
  IsCmd := (w[i] = #0) and ((i = RxLen) or (RxBuf[i] = 32));
end;


procedure CmdTranslate(va: QWord);
var pa: QWord;
begin
  if TranslateVa(va, pa, True) then begin PutS('phys '); PutHex(pa); PutS(#10); end;
end;

procedure CmdDump(pa, len: QWord);
var i: QWord;
begin
  if len = 0 then len := 64;
  if len > 512 then len := 512;
  if not GuestReadable(pa, len) then begin PutS('refused: HV memory'#10); Exit; end;
  for i := 0 to len - 1 do
  begin
    if (i and 15) = 0 then begin if i <> 0 then PutS(#10); PutHex(pa + i); PutS(': '); end;
    PutByte(PByte(pa)[i]); Out(32);
  end;
  PutS(#10);
end;

procedure RunCommand(frame: PQWord);
var pos, k: Integer; a, b: QWord; tsc, rip, arg: QWord; core, reason: Word;
  rk: Cardinal; rb, rl: QWord;
begin
  if RxLen = 0 then Exit;
  pos := 0;
  if IsCmd('help') then
    PutS('status | regs | trace [n] | notes | threads | regions | translate <va> | dump <pa> [len] | stop | go | hostfault'#10)
  else if IsCmd('status') then
  begin
    PutKV('cores        : ', NCores); PutKV('cores up     : ', CoresUp); PutKV('exits        : ', TotalExits);
    PutKV('trace events : ', Trace_Count); PutKV('stopped      : ', Ord(Stopped));
    PutKV('flight dumps : ', FlightDumps); PutKV('last reason  : ', LastReason);
  end
  else if IsCmd('regs') then PrintRegs(frame)
  else if IsCmd('trace') then
  begin
    pos := 5; if not ParseHex(pos, a) then a := 32;
    if a > 256 then a := 256;
    PutS('reason rip arg tsc core (newest first)'#10);
    for k := 0 to Integer(a) - 1 do
      if TraceGetL(k, tsc, core, reason, rip, arg) then
      begin
        PutHex(reason); Out(32); PutHex(rip); Out(32); PutHex(arg); Out(32); PutHex(tsc); Out(32); PutHex(core);
        if reason = $3000 then begin PutS('  note "'); for pos := 0 to 7 do if ((arg shr (8 * pos)) and $FF) >= 32 then Out(Byte((arg shr (8 * pos)) and $FF)); PutS('"'); end;
        PutS(#10);
      end;
  end
  else if IsCmd('translate') then
  begin
    pos := 9; if ParseHex(pos, a) then CmdTranslate(a) else PutS('usage: translate <va>'#10);
  end
  else if IsCmd('dump') then
  begin
    pos := 4; if ParseHex(pos, a) then begin if not ParseHex(pos, b) then b := 64; CmdDump(a, b); end else PutS('usage: dump <pa> [len]'#10);
  end
  else if IsCmd('threads') then PrintThreads
  else if IsCmd('notes') then
  begin
    b := 0;
    for a := 0 to Trace_Capacity - 1 do
      if TraceGetL(a, tsc, core, reason, rip, arg) and (reason = $3000) and (b < 64) then
      begin
        Inc(b); PutS('note "');
        for pos := 0 to 7 do if ((arg shr (8 * pos)) and $FF) >= 32 then Out(Byte((arg shr (8 * pos)) and $FF));
        PutS('"'#10);
      end;
  end
  else if IsCmd('regions') then
  begin
    PutKV('regions      : ', RCount); PutKV('overwritten   : ', RDropped);
    k := 0;
    while RegSnap(k, rk, rb, rl) do begin PutHex(k); PutS(': kind '); PutHex(rk); Out(32); PutHex(rb); Out(32); PutHex(rl); PutS(#10); Inc(k); end;
  end
  else if IsCmd('hostfault') then begin PutS('executing ud2 inside the HV (this core stops)'#10); Hv_Ud2; end
  else if IsCmd('stop') then begin Stopped := True; PutS('stopped: every core parks at its next timer exit (go resumes)'#10); end
  else if IsCmd('go') then begin Stopped := False; PutS('running'#10); end
  else PutS('unknown command (help)'#10);
end;

{ Đọc COM2: gom thành dòng, chạy lệnh khi gặp xuống dòng. Gọi từ exit của đồng hồ ưu tiên; mỗi lần một lõi. }
procedure PollCom2(frame: PQWord);
var c: Byte;
begin
  if not DebugOn then Exit;
  if Hv_SpinTry(@CmdLock) = 0 then Exit;
  SetSink($2F8);
  while (Hv_In8($2F8 + 5) and 1) <> 0 do
  begin
    c := Hv_In8($2F8);
    if (c = 13) or (c = 10) then
    begin
      if RxLen > 0 then begin RunCommand(frame); RxLen := 0; end;
      PutS('hv> ');
    end
    else if (c = 8) or (c = 127) then begin if RxLen > 0 then Dec(RxLen); end
    else if RxLen < 79 then begin RxBuf[RxLen] := c; Inc(RxLen); end;
  end;
  SetSink($3F8);
  Hv_SpinRelease(@CmdLock);
end;

{ CPL hiện hành của guest (DPL của SS). }
function GuestCpl: QWord;
begin GuestCpl := (Q(V_G_SS_AR) shr 5) and 3; end;

{ XSETBV hợp lệ theo SDM (nếu không, CPU sẽ #GP): chỉ XCR0, bit 0 (x87) bật, không bit nào ngoài tập CPU hỗ trợ,
  AVX(2) cần SSE(1), BNDREG(3) và BNDCSR(4) đi cùng nhau, ba bit AVX-512 (5,6,7) đi cùng nhau. Không kiểm thì giá trị xấu
  của guest gây #GP NGAY TRONG HV (chế độ host). }
function XcrValid(idx, val: QWord): Boolean;
var c: array[0..3] of Cardinal; sup: QWord;
begin
  XcrValid := False;
  if idx <> 0 then Exit;
  Hv_Cpuid($D, 0, @c);
  sup := QWord(c[0]) or (QWord(c[3]) shl 32);
  if ((val and 1) = 0) or ((val and not sup) <> 0) then Exit;
  if ((val shr 2) and 1 <> 0) and ((val shr 1) and 1 = 0) then Exit;
  if ((val shr 3) and 1) <> ((val shr 4) and 1) then Exit;
  if (((val shr 5) and 1) <> ((val shr 6) and 1)) or (((val shr 6) and 1) <> ((val shr 7) and 1)) then Exit;
  XcrValid := True;
end;

procedure Hv_HandleExit(frame: PQWord); cdecl;
var
  reason, leaf, sub, gpa, nv, info, vec, qual, g: QWord; regIdx: Cardinal;
  i: Integer; c0, ent: Cardinal;
  c: array[0..3] of Cardinal;
begin
  PerCore := True;   { GS của lõi này đã nạp từ VMCS host }
  reason := Q(V_EXIT_REASON);
  if ((reason and $FFFF) <> 0) and ((reason and $FFFF) <> 28) and ((reason and $FFFF) <> 52) then   { 52 (đồng hồ thăm dò COM2) sẽ làm ngập vòng ghi }   { 0 và 28 tự ghi mục riêng, có thêm thông tin }
    TraceAdd(Word(reason and $FFFF), Q(V_G_RIP), Q(V_QUAL));
  LastReason := reason;
  Inc(TotalExits);
  c0 := Cardinal(Hv_CoreIdx);
  g := EptGen;                                           { đọc MỘT lần: ghi đúng giá trị đã đọc, rồi INVEPT (đúng mô hình trong formal/EptGen.lean) }
  if CoreGen[c0] <> g then begin CoreGen[c0] := g; InvDesc[0] := 0; InvDesc[1] := 0; Hv_Invept(2, @InvDesc); end;
  if (reason and $80000000) <> 0 then DumpAndHalt(frame, 'VM-entry failure');
  case reason and $FFFF of
    0: begin                          { ngoại lệ trong bộ lọc: #PF user, #GP }
      info := Q(V_EXIT_INTINFO); vec := info and $FF;
      TraceAdd(Word($2000 + vec), Q(V_G_RIP), Q(V_QUAL));
      if FlightDumps < MAX_FLIGHT_DUMPS then
      begin
        Inc(FlightDumps);
        if vec = 14 then FlightDump(frame, 'user page fault', vec) else FlightDump(frame, 'general protection fault', vec);
      end;
      if vec = 14 then Hv_WriteCr2(Q(V_QUAL));
      W(V_ENTRY_ERR, Q(V_EXIT_INTERR));
      W(V_ENTRY_INTINFO, QWord($80000000) or (3 shl 8) or vec or (info and (1 shl 11)));   { tiêm lại đúng ngoại lệ đó }
    end;
    28: begin                         { MOV tới CR3 }
      qual := Q(V_QUAL);
      if (qual and $3F) <> 3 then DumpAndHalt(frame, 'unexpected control-register access');
      regIdx := (qual shr 8) and $F;
      if REGMAP[regIdx] < 0 then nv := Q(V_G_RSP) else nv := frame[REGMAP[regIdx]];
      TraceAdd(28, Q(V_G_RIP), nv);
      W(V_G_CR3, nv and not (QWord(1) shl 63));
      Skip(0);
    end;
    10: begin                         { CPUID }
      leaf := frame[0] and $FFFFFFFF; sub := frame[1] and $FFFFFFFF;
      if leaf = $40000000 then
      begin
        c[0] := $40000000; c[1] := $6B6B654E; c[2] := $0056486F; c[3] := 0;   { "Nekk" "oHV" }
      end
      else
      begin
        Hv_Cpuid(Cardinal(leaf), Cardinal(sub), @c);
        if leaf = 1 then c[2] := (c[2] or (Cardinal(1) shl 31)) and not (Cardinal(1) shl 5);
      end;
      frame[0] := c[0]; frame[3] := c[1]; frame[1] := c[2]; frame[2] := c[3];
      Skip(0);
    end;
    55: begin                         { XSETBV }
      if (GuestCpl <> 0) or (not XcrValid(frame[1] and $FFFFFFFF, (frame[2] shl 32) or (frame[0] and $FFFFFFFF))) then
      begin W(V_ENTRY_ERR, 0); W(V_ENTRY_INTINFO, QWord($80000B0D)); end      { #GP(0) cho guest, như CPU thật }
      else begin
        Hv_Xsetbv(Cardinal(frame[1] and $FFFFFFFF), (frame[2] shl 32) or (frame[0] and $FFFFFFFF));
        Skip(0);
      end;
    end;
    13: begin Hv_Wbinvd; Skip(0); end;                { INVD -> WBINVD (an toàn hơn) }
    18: if GuestCpl <> 0 then W(V_ENTRY_INTINFO, QWord($80000306))   { hypercall chỉ cho ring 0 (VMCALL ở ring 3 vẫn gây VM exit): ring 3 nhận #UD như máy không có HV }
    else begin                          { VMCALL: hypercall }
      if frame[0] = HC_WATCH then begin if WatchOn then WatchAdd(frame[6], frame[5], frame[2]); frame[0] := 0; end
      else if frame[0] = HC_ANNOTATE then begin Annotate(frame[6], frame[5]); frame[0] := 0; end
      else if frame[0] = HC_REGION then begin RegionAdd(frame[6], frame[5], frame[2]); frame[0] := 0; end
      else if frame[0] = HC_THREADS then begin
        if (frame[5] >= THR_READ) and (frame[5] <= 4096) and (frame[2] >= 1) and (frame[2] <= 4096) then
        begin ThrBase := frame[6]; ThrStride := frame[5]; ThrCount := frame[2]; frame[0] := 0; end
        else frame[0] := QWord($FFFFFFFFFFFFFFFF);
      end
      else frame[0] := QWord($FFFFFFFFFFFFFFFF);
      Skip(0);
    end;
    19..27: W(V_ENTRY_INTINFO, $80000306);            { lệnh VMX của guest: #UD }
    2: DumpAndHalt(frame, 'TRIPLE FAULT');
    48: begin                         { EPT violation }
      gpa := Q(V_GPA) and not QWord(PAGE - 1);
      if ((Q(V_QUAL) and 2) <> 0) and MtfOk and PageWatched(gpa) then
      begin
        { ghi vào trang có watchpoint: cho đúng một lệnh chạy, rồi MTF-exit để so giá trị }
        for i := 0 to WCount - 1 do
          if (WGpa[i] and not QWord(PAGE - 1)) = gpa then WOld[i] := PQWord(WGpa[i])^;
        PendPage := gpa; PendRip := Q(V_G_RIP);
        if Ept_SetPerm(gpa, PAGE, EPT_RWX) <> EPT_OK then DumpAndHalt(frame, 'EPT update failed (watch release)');
        EptFlush;
        CurProc := CurProc or PROC_MTF; W(V_PROC, CurProc);
      end
      else if not GuestReadable(gpa, 1) and (HvViolations < 8) and ((gpa >= ArenaBase) and (gpa < ArenaBase + ArenaBytes) or (gpa >= Params[1]) and (gpa < Params[1] + Params[2])) then
      begin
        { guest chạm vùng của HV: không cho thấy gì, báo một lần rồi trả #GP(0) cho chính lệnh đó }
        Inc(HvViolations);
        TraceAdd($4000, Q(V_G_RIP), gpa);
        FlightDump(frame, 'guest touched HV memory (injecting #GP)', 13);
        W(V_ENTRY_ERR, 0);
        W(V_ENTRY_INTINFO, QWord($80000B0D));
      end
      else begin
        PutKV('dbg WCount   : ', WCount); PutKV('dbg MtfOk    : ', Ord(MtfOk)); PutKV('dbg gpa page : ', gpa); PutKV('dbg qual&2   : ', Q(V_QUAL) and 2); PutKV('dbg watched  : ', Ord(PageWatched(gpa)));
        if WCount > 0 then PutKV('dbg WGpa[0]  : ', WGpa[0]);
        DumpAndHalt(frame, 'EPT violation (guest touched hidden/unmapped memory)');
      end;
    end;
    37: begin                         { MTF: lệnh ghi đã xong }
      CurProc := CurProc and not PROC_MTF; W(V_PROC, CurProc);
      if Ept_RestrictPerm(PendPage, PAGE, EPT_R or EPT_X) <> EPT_OK then DumpAndHalt(frame, 'EPT update failed (watch re-arm)');
      EptFlush;
      for i := 0 to WCount - 1 do
        if (WGpa[i] and not QWord(PAGE - 1)) = PendPage then
        begin
          nv := PQWord(WGpa[i])^;
          if nv <> WOld[i] then
          begin
            TraceAdd($1000, PendRip, nv);
            if (WHi[i] <> 0) and (nv <> 0) and ((nv < WLo[i]) or (nv > WHi[i])) then
            begin
              PutS(#10'WATCH: value outside allowed range'#10);
              PutKV('watched addr : ', WGpa[i]); PutKV('old value    : ', WOld[i]); PutKV('new value    : ', nv);
              PutKV('range lo     : ', WLo[i]); PutKV('range hi     : ', WHi[i]); PutKV('writer RIP   : ', PendRip);
              DumpAndHalt(frame, 'WATCH assertion failed');
            end;
          end;
        end;
      PendPage := QWord($FFFFFFFFFFFFFFFF);
    end;
    49: DumpAndHalt(frame, 'EPT misconfiguration');
    30: begin                         { I/O vào COM2 (bị giấu): đọc ra 0xFF/0xFFFF.., ghi bị bỏ }
      qual := Q(V_QUAL);
      if (qual and $10) <> 0 then DumpAndHalt(frame, 'string I/O to hidden port');
      if (qual and 8) <> 0 then
      begin
        case qual and 7 of
          0: frame[0] := (frame[0] and not QWord($FF)) or $FF;
          1: frame[0] := (frame[0] and not QWord($FFFF)) or $FFFF;
        else frame[0] := QWord($FFFFFFFF);
        end;
      end;
      Skip(0);
    end;
    52: begin                         { đồng hồ ưu tiên: thăm dò kênh lệnh; "stop" giữ mọi lõi ở đây }
      PollCom2(frame);
      while Stopped do begin PollCom2(frame); Hv_Pause; end;
    end;
    3: GuestReset(0, 3);              { INIT: lõi về trạng thái chờ SIPI }
    4: begin                          { SIPI: lõi bắt đầu ở real mode tại vector << 12 }
      vec := Q(V_QUAL) and $FF;
      GuestReset(vec, 0);
      for i := 0 to 14 do frame[i] := 0;
    end;
  else
    DumpAndHalt(frame, 'unhandled VM-exit');
  end;
  { Exit xảy ra giữa lúc chuyển một sự kiện (ngắt/ngoại lệ) và ta không tiêm gì: phải tiêm lại đúng sự kiện đó, không thì mất nó. }
  if ((reason and $FFFF) <> 0) and ((Q(V_ENTRY_INTINFO) and $80000000) = 0) then
  begin
    info := Q(V_IDT_VEC);
    if (info and $80000000) <> 0 then
    begin
      W(V_ENTRY_INTINFO, info);
      if (info and $800) <> 0 then W(V_ENTRY_ERR, Q(V_IDT_ERR));
      if ((info shr 8) and 7) >= 4 then W(V_ENTRY_ILEN, Q(V_EXIT_ILEN));
    end;
  end;
  { VM-entry IA-32e phải khớp EFER.LMA của guest (lõi phụ đi từ real mode lên long mode mà không qua exit) }
  c0 := Cardinal(Hv_CoreIdx);
  ent := CoreEntry[c0];
  if ((Q(V_G_EFER) shr 10) and 1) <> 0 then ent := ent or (Cardinal(1) shl 9) else ent := ent and not (Cardinal(1) shl 9);
  if ent <> CoreEntry[c0] then begin CoreEntry[c0] := ent; W(V_ENTRY_CTL, ent); end;
end;

procedure Hv_ResumeFailed; cdecl;
begin
  PutS('HV: VMRESUME failed, error '); PutHex(Q(V_INSTR_ERR)); PutS(#10);
  Hv_Halt;
end;

procedure Hv_HostException(vec, err, rip, cs, rfl, rsp: QWord); cdecl;
begin
  Hv_SpinAcquire(@ConLock);
  SetSink($3F8);
  PutS(#10'=== HV: exception inside the hypervisor ==='#10);
  PutKV('core         : ', Hv_CoreIdx);
  PutKV('vector       : ', vec); PutKV('error code   : ', err);
  PutKV('RIP          : ', rip); PutKV('CS           : ', cs);
  PutKV('RFLAGS       : ', rfl); PutKV('RSP          : ', rsp);
  PutKV('(RIP in HV image if inside ', Params[1]);
  Hv_Halt;
end;

{ VMREAD/INVEPT thất bại: HV đang sai (trường VMCS không có / không có VMCS hiện hành): dừng thay vì chạy tiếp với rác. }
procedure Hv_VmFailed(field, kind: QWord); cdecl;
begin
  Hv_SpinAcquire(@ConLock);
  SetSink($3F8);
  if kind = 0 then PutS(#10'=== HV: VMREAD failed ==='#10) else PutS(#10'=== HV: INVEPT failed ==='#10);
  PutKV('field/type   : ', field);
  Hv_Halt;
end;

end.
