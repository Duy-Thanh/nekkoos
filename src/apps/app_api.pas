{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: app_api - userland syscall gateway for Ring-3 applications.
  PORTED FROM: src/apps/API.cs (deleted once every app is Pascal).

  HOW AN APP REACHES THE KERNEL
  An app never links against the kernel and needs no address from it: every
  call is INT 0x80 with the number in RAX, arguments in RCX, RDX, R8, R9 and
  the result in RAX (a second result, where there is one, in RDX). The kernel
  preserves every other general register. Port I/O is plain IN/OUT in ring 3,
  allowed for the ports the process asked for with App_GrantPort.

  Every app calls AppApi_Init first. It does nothing here; the ARM64 version
  of this unit needs it, and app sources are shared.
  =========================================================================
}

unit app_api;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}
{$PACKRECORDS 1}
{$ASMMODE Intel}

interface

{ TMessage and TProcessInfo are deliberately NOT exposed here. A record
    reachable from the interface makes FPC emit RTTI for it and for its field
    types, and lld then fails on
      undefined symbol: RTTI_$SYSTEM_$$_LONGWORD$indirect
    which is exactly the trap documented in AGENTS.md §6.3b. The layouts live
    in the implementation section; callers pass a raw Pointer and read the
    fields through the accessors below, which keeps the layout in one place
    and the link clean. }

{ MUST be the first call in every app. }
procedure AppApi_Init;

{ Convenience wrappers matching the C# delegate* signatures. These are
  declared with plain types rather than procedural types on purpose: a
  procedural type is fine under TYPEINFO OFF, but casting a raw address to
  one at every call site is noisier than a wrapper. }
procedure App_Print(msg: PWord);
procedure App_Exit;
procedure App_SendIPC(destPid, msgType: Cardinal; payload: QWord);
function  App_AllocMem(size: QWord): QWord;
procedure App_GrantPort(port: Word);
function  App_ReceiveIPC(msg: Pointer): LongInt;
function  App_GetSharedMem: QWord;
function  App_GetChar: Word;
{ What a shell needs from the kernel (proc_syscalls.pas). kind: 0 free MiB,
  1 uptime in ms (both returned); 2 prints the PCI list; 3 prints the clock. }
function  App_SysInfo(kind: Cardinal): QWord;
{ Start the program `name` from the volume; background = a daemon (needs
  CAP_SPAWN_DAEMON). Returns 1 on success. }
function  App_SpawnImage(name: PWord; image: Pointer; len: QWord; background: Boolean): QWord;
{ 0 shut down, 1 reboot; needs CAP_POWER. Does not return on success. }
procedure App_Power(op: Cardinal);
{ End this session and show the login screen again. }
procedure App_Logout;
function  App_GetThreadUID(targetTid: Cardinal): Cardinal;
procedure App_SetUID(uid: Cardinal);
{ The foreground thread, or all ones. Slot 116. }
function  App_GetForeground: QWord;
function  App_GetUID: Cardinal;
{ Unique per process; 0 when the thread slot holds none. A slot id alone can
  be reused by a later process. Slot 114. }
function  App_ThreadSerial(tid: Cardinal): QWord;
function  App_GetGID: Cardinal;
procedure App_Yield;
procedure App_WaitIPC;
function  App_GetThreadGID(targetTid: Cardinal): Cardinal;
procedure App_SetGID(gid: Cardinal);
{ Fill a process record (55 bytes, read it with App_Proc*) for thread `tid`.
  `info` names the buffer: pass a pointer to your own record, or nil to use a
  buffer inside app_api (overwritten by the next call). On success (1) `info`
  points at the filled record. The kernel writes the record WHERE info points;
  this wrapper used to pass the address of the `info` variable itself, so the
  kernel wrote 55 bytes over an 8-byte pointer on the caller's stack and
  top.exe died with a GPF on return. }
function  App_GetProcessInfo(tid: Cardinal; var info: Pointer): LongInt;
{ The bare syscall: `buf` goes to the kernel as given, nil included. }
function  App_GetProcessInfoRaw(tid: Cardinal; buf: Pointer): LongInt;
procedure App_Clear(color: Cardinal);
procedure App_Sleep(ms: QWord);
function  App_GetUptime: QWord;
function  App_GetRsdp: QWord;
function  App_MapPhys(phys, size: QWord): QWord;
procedure App_ReportHardware(tid: Cardinal; a, b: QWord);
function  App_GetPIDByName(name: PWord): LongInt;
procedure App_ResetCursor;
function  App_RequestFramebuffer: QWord;
{ Console server only: take over the text screen. Returns the address of the
  output ring (0 = refused); `cursor` is the text cursor at that moment. }
function  App_ConsoleAttach(out cursor: QWord): QWord;
function  App_GetScreenInfo(out w, h, ppsl: QWord): LongInt;
{ Create a shared buffer owned by destPid (0 = the caller's own).
  Args: destPid in RCX, page count in RDX, out-pointer in R8. The kernel
  returns the caller's address in RAX and the TARGET's address in RBX. }
function  App_CreateSharedBuffer(destPid: Cardinal; numPages: QWord;
  out targetVAddr: QWord): QWord;
{ Return `pages` pages of your own memory starting at `addr` (page aligned) to
  the system; result = pages actually released. Slot 37. }
function  App_FreeMem(addr, pages: QWord): QWord;
{ Keep only the capabilities in `keep` (see caps.pas); returns what is left. }
function  App_DropCaps(keep: QWord): QWord;
{ Synchronous call: send (msgType, payload) to thread `target` and wait for its
  App_Reply. Returns 1 and the answer in `reply^`, or 0 when refused or when no
  answer came within a few seconds. }
function  App_Call(target, msgType, payload: QWord; reply: PQWord): QWord;
{ Answer the thread `client` that called us; the kernel refuses anyone else. }
function  App_Reply(client, value: QWord): QWord;
{ Auth server only (CAP_AUTHORITY): raise thread `target` to root. Slot 112. }
{ Terminate another thread (needs CAP_KILL). Slot 115. }
function  App_Terminate(tid: QWord): QWord;
function  App_Elevate(target: QWord): QWord;
{ Give the rights back after an elevation: (uid, gid, caps). Slot 113. }
function  App_Unelevate(uid, gid, caps: QWord): QWord;
{ Syscall 52: point the kernel console at another framebuffer (root only).
  The kernel reads (framebuffer, width, height, scanline); the old wrapper took
  a thread id, which matched nothing. No app calls it yet. }
procedure App_RedirectTerminal(newFb: QWord; w, h, scanLine: Cardinal);
function  App_InByte(port: Word): Word;
procedure App_OutByte(port: Word; value: Word);
function  App_InWord(port: Word): Word;
procedure App_OutWord(port: Word; value: Word);
function  App_InDword(port: Word): Cardinal;
procedure App_OutDword(port: Word; value: Cardinal);

{ Field accessors for the private records. A pointer of nil yields a zero /
  no-op, so callers do not need to bounds-check. }
function App_MsgType(p: Pointer): Cardinal;
function App_MsgSender(p: Pointer): Cardinal;
function App_MsgReceiver(p: Pointer): Cardinal;
function App_MsgPayload(p: Pointer): QWord;
procedure App_MsgPayloadSet(p: Pointer; v: QWord);

function App_ProcID(p: Pointer): Cardinal;
function App_ProcUID(p: Pointer): Cardinal;
function App_ProcGID(p: Pointer): Cardinal;
function App_ProcActive(p: Pointer): Byte;
function App_ProcHeap(p: Pointer): QWord;
function App_ProcCpuTicks(p: Pointer): QWord;
function App_ProcPhysPages(p: Pointer): Cardinal;
function App_ProcVirtPages(p: Pointer): Cardinal;
function App_ProcName(p: Pointer; dest: PWord; destChars: Integer): Integer;

implementation

{ --- Record layouts, implementation only (see the note in the interface) ---
  These mirror the kernel's C# originals byte for byte. TMessage is 24 bytes
  (4+4+4+4+8). }
type
  PMessage = ^TMessage;
  TMessage = packed record
    { 'Type' is a reserved word in Pascal, hence MsgType. The ABI is the
      position and width, not the name. }
    MsgType:  Cardinal;
    Sender:   Cardinal;
    Receiver: Cardinal;
    Padding:  Cardinal;
    Payload:  QWord;
  end;

  PProcessInfo = ^TProcessInfo;
  TProcessInfo = packed record
    ID:            Cardinal;
    UID:           Cardinal;
    GID:           Cardinal;
    Active:        Byte;
    IsJailed:      Byte;
    IsPhantomDead: Byte;
    HeapMemory:    QWord;
    Name:          array[0..15] of Byte;
    CpuTicks:      QWord;
    PhysPages:     Cardinal;
    VirtPages:     Cardinal;
  end;

{ --- TMessage field accessors --- }
function App_MsgType(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_MsgType := PMessage(p)^.MsgType; end;

function App_MsgSender(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_MsgSender := PMessage(p)^.Sender; end;

function App_MsgReceiver(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_MsgReceiver := PMessage(p)^.Receiver; end;

function App_MsgPayload(p: Pointer): QWord; inline;
begin if p = nil then exit; App_MsgPayload := PMessage(p)^.Payload; end;

procedure App_MsgPayloadSet(p: Pointer; v: QWord); inline;
begin if p = nil then exit; PMessage(p)^.Payload := v; end;

{ --- TProcessInfo field accessors --- }
function App_ProcID(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_ProcID := PProcessInfo(p)^.ID; end;

function App_ProcUID(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_ProcUID := PProcessInfo(p)^.UID; end;

function App_ProcGID(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_ProcGID := PProcessInfo(p)^.GID; end;

function App_ProcActive(p: Pointer): Byte; inline;
begin if p = nil then exit; App_ProcActive := PProcessInfo(p)^.Active; end;

function App_ProcIsJailed(p: Pointer): Byte; inline;
begin if p = nil then exit; App_ProcIsJailed := PProcessInfo(p)^.IsJailed; end;

function App_ProcIsPhantomDead(p: Pointer): Byte; inline;
begin if p = nil then exit; App_ProcIsPhantomDead := PProcessInfo(p)^.IsPhantomDead; end;

function App_ProcHeap(p: Pointer): QWord; inline;
begin if p = nil then exit; App_ProcHeap := PProcessInfo(p)^.HeapMemory; end;

function App_ProcCpuTicks(p: Pointer): QWord; inline;
begin if p = nil then exit; App_ProcCpuTicks := PProcessInfo(p)^.CpuTicks; end;

function App_ProcPhysPages(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_ProcPhysPages := PProcessInfo(p)^.PhysPages; end;

function App_ProcVirtPages(p: Pointer): Cardinal; inline;
begin if p = nil then exit; App_ProcVirtPages := PProcessInfo(p)^.VirtPages; end;

{ Process name as a NUL-terminated UTF-16 string, copied into the caller's
  buffer because the record is private. Returns bytes copied. }
function App_ProcName(p: Pointer; dest: PWord; destChars: Integer): Integer;
var
  src: PProcessInfo;
  i: Integer;
begin
  App_ProcName := 0;
  if (p = nil) or (dest = nil) or (destChars <= 0) then Exit;
  src := PProcessInfo(p);
  i := 0;
  while (i < 16) and (i < destChars - 1) do
  begin
    dest[i] := Word(src^.Name[i]);
    if src^.Name[i] = 0 then
    begin
      Inc(i);
      Break;
    end;
    Inc(i);
  end;
  dest[i] := 0;
  App_ProcName := i;
end;

{ ── The trap ─────────────────────────────────────────────────────────────── }

{ Arrives as SysV: nr=RDI, a1=RSI, a2=RDX, a3=RCX, a4=R8. }
function Sys(nr, a1, a2, a3, a4: QWord): QWord; cdecl; assembler; nostackframe;
asm
  mov r9, r8
  mov r8, rcx
  mov rcx, rsi
  mov rax, rdi
  int $80
end;

{ For calls with a second result (in RDX), stored through `second`. The kernel
  preserves every other register, so R9 survives the trap. }
function SysPair(nr, a1, a2: QWord; second: PQWord): QWord; cdecl; assembler; nostackframe;
asm
  mov r9, rcx
  mov rax, rdi
  mov rcx, rsi
  int $80
  mov [r9], rdx
end;

procedure AppApi_Init;
begin
end;

procedure App_Print(msg: PWord);
begin Sys(1, QWord(msg), 0, 0, 0); end;

procedure App_Exit;
begin Sys(0, 0, 0, 0, 0); end;

procedure App_SendIPC(destPid, msgType: Cardinal; payload: QWord);
begin Sys(5, destPid, msgType, payload, 0); end;

function App_AllocMem(size: QWord): QWord;
begin App_AllocMem := Sys(6, size, 0, 0, 0); end;

procedure App_GrantPort(port: Word);
begin Sys(7, port, 0, 0, 0); end;

function App_ReceiveIPC(msg: Pointer): LongInt;
begin App_ReceiveIPC := LongInt(Sys(8, QWord(msg), 0, 0, 0)); end;

function App_GetSharedMem: QWord;
begin App_GetSharedMem := Sys(99, 0, 0, 0, 0); end;

var
  KbdPid: LongInt = -1;

const
  KbdName: array[0..7] of Word = (Ord('K'), Ord('B'), Ord('D'), Ord('.'), Ord('E'), Ord('X'), Ord('E'), 0);
  KBD_GETCHAR = $B201;

{ Asks the keyboard server (a program like any other) for the next key. 0
  means no key, no permission to read keys, or no server. }
function App_GetChar: Word;
var
  answer: QWord;
begin
  App_GetChar := 0;
  if KbdPid < 0 then KbdPid := LongInt(Sys(14, QWord(@KbdName[0]), 0, 0, 0));
  if KbdPid < 0 then Exit;
  if App_Call(QWord(KbdPid), KBD_GETCHAR, 0, @answer) = 1 then
    App_GetChar := Word(answer)
  else
    KbdPid := -1;            { the server may have been restarted: look it up again }
end;

function App_GetForeground: QWord;
begin App_GetForeground := Sys(116, 0, 0, 0, 0); end;

function App_SysInfo(kind: Cardinal): QWord;
begin App_SysInfo := Sys(108, kind, 0, 0, 0); end;

function App_SpawnImage(name: PWord; image: Pointer; len: QWord; background: Boolean): QWord;
begin App_SpawnImage := Sys(109, QWord(name), QWord(image), len, QWord(Ord(background))); end;

procedure App_Power(op: Cardinal);
begin Sys(110, op, 0, 0, 0); end;

procedure App_Logout;
begin Sys(111, 0, 0, 0, 0); end;

function App_GetThreadUID(targetTid: Cardinal): Cardinal;
begin App_GetThreadUID := Cardinal(Sys(90, targetTid, 0, 0, 0)); end;

procedure App_SetUID(uid: Cardinal);
begin Sys(91, uid, 0, 0, 0); end;

function App_GetUID: Cardinal;
begin App_GetUID := Cardinal(Sys(89, 0, 0, 0, 0)); end;

procedure App_Yield;
begin Sys(98, 0, 0, 0, 0); end;

procedure App_WaitIPC;
begin Sys(100, 0, 0, 0, 0); end;

function App_ThreadSerial(tid: Cardinal): QWord;
begin App_ThreadSerial := Sys(114, tid, 0, 0, 0); end;

function App_GetGID: Cardinal;
begin App_GetGID := Cardinal(Sys(92, $FFFFFFFF, 0, 0, 0)); end;

function App_GetThreadGID(targetTid: Cardinal): Cardinal;
begin App_GetThreadGID := Cardinal(Sys(92, targetTid, 0, 0, 0)); end;

procedure App_SetGID(gid: Cardinal);
begin Sys(93, gid, 0, 0, 0); end;

var
  ProcInfoBuf: array[0..63] of Byte;

function App_GetProcessInfoRaw(tid: Cardinal; buf: Pointer): LongInt;
begin App_GetProcessInfoRaw := LongInt(Sys(10, tid, QWord(buf), 0, 0)); end;

function App_GetProcessInfo(tid: Cardinal; var info: Pointer): LongInt;
begin
  if info = nil then info := @ProcInfoBuf[0];
  App_GetProcessInfo := App_GetProcessInfoRaw(tid, info);
end;

procedure App_Clear(color: Cardinal);
begin Sys(3, color, 0, 0, 0); end;

procedure App_Sleep(ms: QWord);
begin Sys(97, ms, 0, 0, 0); end;

function App_GetUptime: QWord;
begin App_GetUptime := Sys(96, 0, 0, 0, 0); end;

function App_GetRsdp: QWord;
begin App_GetRsdp := Sys(11, 0, 0, 0, 0); end;

function App_MapPhys(phys, size: QWord): QWord;
begin App_MapPhys := Sys(12, phys, size, 0, 0); end;

procedure App_ReportHardware(tid: Cardinal; a, b: QWord);
begin Sys(13, tid, a, b, 0); end;

function App_GetPIDByName(name: PWord): LongInt;
begin App_GetPIDByName := LongInt(Sys(14, QWord(name), 0, 0, 0)); end;

procedure App_ResetCursor;
begin Sys(399, 0, 0, 0, 0); end;

function App_ConsoleAttach(out cursor: QWord): QWord;
begin
  cursor := 0;
  App_ConsoleAttach := SysPair(117, 0, 0, @cursor);
end;

function App_RequestFramebuffer: QWord;
begin App_RequestFramebuffer := Sys(50, 0, 0, 0, 0); end;

function App_GetScreenInfo(out w, h, ppsl: QWord): LongInt;
{ Syscall 51 writes through the three pointers. }
begin
  w := 0; h := 0; ppsl := 0;
  App_GetScreenInfo := LongInt(Sys(51, QWord(@w), QWord(@h), QWord(@ppsl), 0));
end;

function App_CreateSharedBuffer(destPid: Cardinal; numPages: QWord;
  out targetVAddr: QWord): QWord;
begin
  targetVAddr := 0;
  App_CreateSharedBuffer := SysPair(101, destPid, numPages, @targetVAddr);
end;

function App_Terminate(tid: QWord): QWord;
begin App_Terminate := Sys(115, tid, 0, 0, 0); end;

function App_Elevate(target: QWord): QWord;
begin App_Elevate := Sys(112, target, 0, 0, 0); end;

function App_Unelevate(uid, gid, caps: QWord): QWord;
begin App_Unelevate := Sys(113, uid, gid, caps, 0); end;

function App_FreeMem(addr, pages: QWord): QWord;
begin App_FreeMem := Sys(103, addr, pages, 0, 0); end;

function App_DropCaps(keep: QWord): QWord;
begin App_DropCaps := Sys(104, keep, 0, 0, 0); end;

function App_Call(target, msgType, payload: QWord; reply: PQWord): QWord;
begin
  reply^ := 0;
  if Sys(105, target, msgType, payload, 0) = 0 then App_Call := 0
  else App_Call := SysPair(107, 0, 0, reply);
end;

function App_Reply(client, value: QWord): QWord;
begin App_Reply := Sys(106, client, value, 0, 0); end;

procedure App_RedirectTerminal(newFb: QWord; w, h, scanLine: Cardinal);
begin Sys(52, newFb, w, h, scanLine); end;

{ ── Port I/O (SysV: port in DI, value in ESI) ──────────────────────────────── }

function App_InByte(port: Word): Word; assembler; nostackframe;
asm
  mov dx, di
  xor eax, eax
  in al, dx
end;

procedure App_OutByte(port: Word; value: Word); assembler; nostackframe;
asm
  mov eax, esi
  mov dx, di
  out dx, al
end;

function App_InWord(port: Word): Word; assembler; nostackframe;
asm
  mov dx, di
  xor eax, eax
  in ax, dx
end;

procedure App_OutWord(port: Word; value: Word); assembler; nostackframe;
asm
  mov eax, esi
  mov dx, di
  out dx, ax
end;

function App_InDword(port: Word): Cardinal; assembler; nostackframe;
asm
  mov dx, di
  in eax, dx
end;

procedure App_OutDword(port: Word; value: Cardinal); assembler; nostackframe;
asm
  mov eax, esi
  mov dx, di
  out dx, eax
end;

end.
