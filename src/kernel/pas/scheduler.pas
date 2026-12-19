{
  =========================================================================
  NekkoOS — scheduler.pas

  Owns the scheduler state that used to live in the C# `static class Scheduler`
  (src/kernel/Thread.cs), and calls its services directly instead of through
  the raw function-pointer table that Sched_SetCallbacks_Pas used to install.
  That indirection existed only because the callees were C#; they are now
  Pascal units, so the dependency graph decides the binding:

    pmm, vmm, ipc, terminal, prng, gdt, apic, kstate, kstring, libc,
    scheduler_dispatch  ->  imported with `uses` (no unit imports this one)

  Two resources are still owned by C# and cannot be imported, so their handles
  are published into this unit instead of being called through a callback:

    * the IPC queue (IPC.queue / IPC.MAX_MESSAGES live in IPC.cs)
      -> Sched_SetIpcQueue, consumed by IPC_ClearMailbox via `uses ipc`
    * the idle-loop entry point (Program.KernelIdleLoop, a C# method with a
      managed body that also drives StrandScheduler and the daemons)
      -> Sched_SetIdleLoop, defaulting to Sched_IdleLoopProc

  CRITICAL: every type is declared in the implementation section. A record
  reachable from the interface makes FPC emit RTTI, which lld cannot resolve
  (AGENTS.md §2.4 / §6.3), so the interface speaks in Pointer. Verify with
  `objdump -t build/scheduler.o | grep -i rtti` — the count must be 0.
  =========================================================================
}
unit scheduler;

{$mode objfpc}
{$h+}
{$inline on}
{$TYPEINFO OFF}
{$PACKRECORDS 1}
{$DEFINE SCHED_OWN_YIELD_HANDLER}

interface

uses arch_interface;

const
  { Thread table and per-core arrays both hold 256 entries; the APIC window
    walker assumes the same bound. }
  SCHED_MAX_CORES   = 256;
  SCHED_MAX_THREADS = 256;

  { Priority 99 marks an idle task: pinned to its core and skipped by the
    VRuntime scan in scheduler_dispatch. }
  SCHED_IDLE_PRIORITY = 99;
  { Weight of a kernel task in the fair scheduler; same as an ordinary app. }
  SCHED_KERNEL_TASK_PRIORITY = 5;

  { 64 pages for the thread table (256 x 672 B needs 41), 4 for a stack.
    Stacks are counted in QWord slots: 2048 = 16 KiB. }
  SCHED_THREADS_PAGES = 64;
  SCHED_STACK_PAGES   = 4;
  SCHED_STACK_SLOTS   = 2048;

{ ── Scheduler state ────────────────────────────────────────────────────── }

{ Base of the thread table. Pointer, not TThread — the layout is private. }
function Sched_GetThreads: Pointer;
function Sched_GetThreadCount: Integer;
function Sched_IsReady: Boolean;
procedure Sched_SetReady(v: Boolean);
function Sched_GetForegroundTask: Integer;
procedure Sched_SetForegroundTask(v: Integer);
function Sched_GetCurrentThreadIds: PInteger;
function Sched_GetIdleThreadIds: PInteger;
function Sched_GetDyingThreadPerCore: PInteger;

{ System tick counter. The timer ISR is the only writer; it must use
  Sched_BumpSystemTicks so the increment stays atomic. }
function Sched_GetSystemTicks: QWord;
procedure Sched_SetSystemTicks(ticks: QWord);
function Sched_BumpSystemTicks(delta: QWord): QWord;

{ Id of the thread running on the calling core, 0 when it cannot be
  determined. Deliberately fail-safe: every caller indexes the thread table
  with the result. }
function Sched_GetCurrentThreadId: Integer;

{ ── Handles for state the C# side still owns ───────────────────────────── }

{ IPC.queue / IPC.MAX_MESSAGES. Until this is published, mailbox clearing
  falls back to the callback Sched_SetCallbacks_Pas may have installed. }
procedure Sched_SetIpcQueue(queue: Pointer; maxMessages: Integer);

{ Address of the routine entered when an idle task is first scheduled.
  Defaults to Sched_IdleLoopProc; Program.KernelIdleLoop is preferred once
  Sched_SetIdleLoop hands its address over. }
procedure Sched_SetIdleLoop(idleLoop: Pointer);
function Sched_GetIdleLoop: Pointer;

{ ── Thread.cs public API ───────────────────────────────────────────────── }

procedure Sched_Init;
procedure Sched_CreateIdleTaskForCore(coreId: Cardinal);

{ The yield ISR entry. Hardware.asm has `extern YieldHandler`, which C#
  Thread.cs still defines; exporting the same symbol from here as well would
  be a duplicate definition. Flip SCHED_OWN_YIELD_HANDLER at the commit that
  deletes Thread.cs to take the entry over. }
{$IFDEF SCHED_OWN_YIELD_HANDLER}
function Sched_YieldHandler(currentRsp: QWord): QWord; cdecl; public name 'YieldHandler';
{$ELSE}
function Sched_YieldHandler(currentRsp: QWord): QWord; cdecl; public name 'Sched_YieldHandler_Pas';
{$ENDIF}

function  Sched_SwitchTask(currentRsp: QWord): QWord;
function  Sched_GetFreeThreadSlot: Integer;
procedure Sched_CreateTask(entryPoint: QWord);

{ Returns the new thread id, or -1 when nothing was created. Callers that
  only need the side effect may ignore it (Thread.cs has both overloads). }
function  Sched_CreateUserTask(entryPoint, appPml4: QWord;
  isForeground, isJailed, forceRoot: Boolean; grant: QWord; processName: PWord;
  imagePages: Cardinal; priority: Byte): Integer;

function  Sched_GetThreadWaitingOn(index: Integer): Cardinal;
{ Unique per process, 0 when the slot holds no live process. }
function  Sched_GetThreadSerial(index: Integer): QWord;
procedure Sched_SetThreadWaitingOn(index: Integer; v: Cardinal);
function  Sched_GetThreadReply(index: Integer): QWord;
procedure Sched_SetThreadReply(index: Integer; v: QWord);
function  Sched_GetThreadCaps(index: Integer): QWord;
procedure Sched_SetThreadCaps(index: Integer; v: QWord);
function  Sched_GetThreadElevated(index: Integer): Byte;
procedure Sched_SetThreadElevated(index: Integer; v: Byte);
procedure Sched_TerminateTask(id: Integer);
procedure Sched_TerminateCurrentTask;

function  Sched_GetCS: Word;
function  Sched_GetSS: Word;
procedure Sched_Yield;
procedure Sched_SaveFPU(buffer: Pointer);
procedure Sched_RestoreFPU(buffer: Pointer);
function  Sched_GetRflags: QWord;
procedure Sched_LockScheduler;
procedure Sched_UnlockScheduler;

{ True when interrupts were enabled on entry, so the caller can restore them.
  Both wrap GlobalSchedLock from Hardware.asm — the same lock the C# side
  reached through Arch.LockScheduler. }
function  Sched_AcquireSchedLockSafe: Boolean;
procedure Sched_ReleaseSchedLockSafe(irqWasEnabled: Boolean);

{ ── Per-thread field accessors ────────────────────────────────────────────
  TThread stays private, so every other module reaches a field through these.
  All of them bounds-check the index and answer 0 / no-op when it is bad. }

function Sched_GetThreadActive(index: Integer): Byte;
procedure Sched_SetThreadActive(index: Integer; v: Byte);
function Sched_GetThreadJailed(index: Integer): Byte;
procedure Sched_SetThreadJailed(index: Integer; v: Byte);
function Sched_GetThreadPhantomDead(index: Integer): Byte;
procedure Sched_SetThreadPhantomDead(index: Integer; v: Byte);
function Sched_GetThreadUID(index: Integer): Cardinal;
procedure Sched_SetThreadUID(index: Integer; v: Cardinal);
function Sched_GetThreadGID(index: Integer): Cardinal;
procedure Sched_SetThreadGID(index: Integer; v: Cardinal);
function Sched_GetThreadParentId(index: Integer): Integer;
procedure Sched_SetThreadParentId(index: Integer; v: Integer);
function Sched_GetThreadCore(index: Integer): Integer;
procedure Sched_SetThreadCore(index: Integer; v: Integer);
function Sched_GetThreadRsp(index: Integer): QWord;
procedure Sched_SetThreadRsp(index: Integer; v: QWord);
function Sched_GetThreadKernelStackTop(index: Integer): QWord;
procedure Sched_SetThreadKernelStackTop(index: Integer; v: QWord);
function Sched_GetThreadHeapBase(index: Integer): QWord;
function Sched_GetThreadHeapStart(index: Integer): QWord;
procedure Sched_SetThreadHeapBase(index: Integer; v: QWord);
function Sched_GetThreadName(index: Integer): PByte;
function Sched_GetThreadCpuTicks(index: Integer): QWord;
function Sched_GetThreadPhysPages(index: Integer): Cardinal;
procedure Sched_SetThreadPhysPages(index: Integer; v: Cardinal);
function Sched_GetThreadVirtPages(index: Integer): Cardinal;
procedure Sched_SetThreadVirtPages(index: Integer; v: Cardinal);
function Sched_GetThreadWakeUpTick(index: Integer): QWord;
procedure Sched_SetThreadWakeUpTick(index: Integer; v: QWord);
function Sched_GetThreadVRuntime(index: Integer): QWord;
procedure Sched_SetThreadVRuntime(index: Integer; v: QWord);
function Sched_BumpThreadVRuntime(index: Integer; delta: QWord): QWord;
function Sched_GetThreadPriority(index: Integer): Byte;
procedure Sched_SetThreadPriority(index: Integer; v: Byte);
function Sched_GetThreadTextColor(index: Integer): Cardinal;
procedure Sched_SetThreadTextColor(index: Integer; v: Cardinal);
function Sched_GetThreadFpuState(index: Integer): Pointer;
procedure Sched_SetThreadAddrSpace(index: Integer; v: QWord);
{ Address-space root regardless of the thread's state (the _Pas accessor the
  APIC uses answers 0 for an inactive thread). }
function Sched_GetThreadAddrSpaceRaw(index: Integer): QWord;
function Sched_GetThreadSharedMemPhys(index: Integer): QWord;
procedure Sched_SetThreadSharedMemPhys(index: Integer; v: QWord);
function Sched_GetThreadSharedMemVirt(index: Integer): QWord;
procedure Sched_SetThreadSharedMemVirt(index: Integer; v: QWord);

{ Read a live thread's address-space root (physical PML4), or 0 when the
  index is out of range or the thread is inactive. The APIC uses this to map
  its MMIO window into every live address space. TThread's layout stays
  private to this unit, which is why the field is reached through an
  accessor instead of a shared struct. }
function Sched_GetThreadAddrSpace_Pas(index: Integer): QWord; cdecl;

implementation

uses
  libc, kstring, prng, kstate, pmm, arch_hal, ipc, terminal,
  scheduler_dispatch, caps;

type TDebugHookFn = procedure(op, a, b, c: QWord); cdecl;

{ ── TThread — implementation only, no RTTI ──────────────────────────────── }
type
  TThread = packed record
    Rsp:            QWord;
    Active:         Byte;    { 0 dead, 1 runnable, 2 sleeping,
                               3 being created, 4 zombie }
    IsJailed:       Byte;
    IsPhantomDead:  Byte;
    Elevated:       Byte;    { 1 while the auth server has raised this thread to root }
    ParentId:       Integer;
    ExecutingOnCore:Integer;
    WaitingOn:      Cardinal;   { 0, or (thread being called) + 1: blocked in IpcCall }
    ReplyValue:     QWord;      { what that thread answered }
    AppHeapBase:    QWord;
    KernelStackTop: QWord;
    AddrSpace:      QWord;   { [ARCH] address-space root (x86_64: PML4 phys) }
    UID:            Cardinal;
    GID:            Cardinal;
    SharedMemPhys:  QWord;
    SharedMemVirt:  QWord;
    Name:           array[0..15] of Byte;
    CpuTicks:       QWord;
    PhysPages:      Cardinal;
    VirtPages:      Cardinal;
    WakeUpTick:     QWord;
    VRuntime:       QWord;
    Priority:       Byte;
    TextColor:      Cardinal;
    Caps:           QWord;   { rights, see caps.pas; took 8 of the former padding }
    Padding3:       array[0..2] of Byte;
    FpuState:       array[0..511] of Byte;
    { Appended after FpuState so no offset above moves. Serial identifies one
      process for its whole life: a thread-table slot is reused, the serial
      never is. 0 = no live process. The second field keeps the record a
      multiple of 16 bytes, which FXSAVE needs for FpuState of every slot. }
    Serial:         QWord;
    HeapStart:      QWord;   { first address AllocMem/MapPhys/... can hand out; FreeMem may only touch [HeapStart, AppHeapBase) }
  end;
  PThread = ^TThread;

  { Legacy callback shapes, kept only for the two services C# still owns.
    FPC emits no RTTI for procedural types under TYPEINFO OFF. }
  TFnGetPtr      = function: Pointer; cdecl;
  TFnClearMailbox = procedure(tid: Cardinal); cdecl;

  { Everything Sched_* owns. Grouped in a record so the legacy cdecl shims can
    run the same code over caller-supplied state without touching the real one. }
  TSchedState = record
    Threads:         PThread;
    ThreadCount:     Integer;
    Ready:           Boolean;
    ForegroundTask:  Integer;
    CurrentIds:      PInteger;
    IdleIds:         PInteger;
    DyingIds:        PInteger;
    SystemTicks:     QWord;
  end;

{ ── Module state ────────────────────────────────────────────────────────── }

var
  St: TSchedState = (
    Threads: nil; ThreadCount: 0; Ready: False; ForegroundTask: -1;
    CurrentIds: nil; IdleIds: nil; DyingIds: nil; SystemTicks: 0);

  { Source of Thread.Serial; only touched with the scheduler lock held. }
  NextSerial: QWord = 0;

  { Handles published by the C# side. See Sched_SetIpcQueue / Sched_SetIdleLoop. }
  IpcQueue:      Pointer = nil;
  IpcMaxMessages: Integer = 0;
  IdleLoopFn:    Pointer = nil;

  { Legacy fallbacks, installed by Sched_SetCallbacks_Pas. Consulted only when
    the corresponding handle above has not been published, so a C# caller that
    still registers its callbacks keeps working. }
  cb_IpcClearBox:  Pointer = nil;
  cb_GetIdleLoop:  Pointer = nil;

{ ── Diagnostics ─────────────────────────────────────────────────────────── }

procedure TermFatal(const msg: AnsiString); inline;
begin
  Terminal_SetColor_Pas($00FF0000);
  Terminal_Print_Pas(W(msg));
end;

procedure TermWarn(const msg: AnsiString); inline;
begin
  Terminal_SetColor_Pas($00FF00);
  Terminal_Print_Pas(W(msg));
end;

{ ── Small helpers ───────────────────────────────────────────────────────── }

{ Physical PML4 of the kernel address space. VMM.PML4 in the C# original. }
function KernelRoot: QWord; inline;
begin
  KernelRoot := Hal_KernelAddressSpace;
end;

{ Physical-memory bound in bytes, used to reject bogus CR3 / stack values. }
function PhysLimit: QWord; inline;
begin
  PhysLimit := PMM_GetTotalPages * 4096;
end;

{ Raw core id from the platform; callers range-check it where it matters. }
function ReadCoreId: Cardinal; inline;
begin
  Result := Hal_CurrentCoreId;
end;

{ Mirror the table into kstate so Sched_GetThreadAddrSpace_Pas and the APIC
  window walker (apic.pas) keep seeing a live thread table. }
procedure PublishState; inline;
begin
  kstate_Threads     := Pointer(St.Threads);
  if kstate_DebugHook <> nil then TDebugHookFn(kstate_DebugHook)(4, QWord(St.Threads), SizeOf(TThread), 256);
  kstate_ThreadCount := St.ThreadCount;
end;

{ Resolve a thread index to a record, or nil when it is out of range. }
function ThreadAt(index: Integer; out t: PThread): Boolean; inline;
begin
  Result := (St.Threads <> nil) and (index >= 0) and (index < St.ThreadCount);
  if Result then t := @St.Threads[index] else t := nil;
end;

{ ── Scheduler lock / yield primitives (Thread.cs statics) ───────────────── }

function Sched_GetCS: Word;
begin
  Sched_GetCS := Arch_GetCS;
end;

function Sched_GetSS: Word;
begin
  Sched_GetSS := Arch_GetSS;
end;

procedure Sched_Yield;
begin
  Arch_ForceYield;
end;

procedure Sched_SaveFPU(buffer: Pointer);
begin
  Arch_SaveFPU(buffer);
end;

procedure Sched_RestoreFPU(buffer: Pointer);
begin
  Arch_RestoreFPU(buffer);
end;

function Sched_GetRflags: QWord;
begin
  Sched_GetRflags := Arch_GetFlags;
end;

procedure Sched_LockScheduler;
begin
  Arch_LockScheduler;
end;

procedure Sched_UnlockScheduler;
begin
  Arch_UnlockScheduler;
end;

function Sched_AcquireSchedLockSafe: Boolean;
begin
  Result := Hal_InterruptsEnabled;
  Arch_DisableInterrupts;
  Arch_LockScheduler;
end;

procedure Sched_ReleaseSchedLockSafe(irqWasEnabled: Boolean);
begin
  Arch_UnlockScheduler;
  if irqWasEnabled then Arch_EnableInterrupts;
end;

{ ── Default idle task body ────────────────────────────────────────────────
  Used only when nobody has published an idle-loop address. It is the
  KernelIdleLoop skeleton minus the parts that cannot exist here: the strand
  cycle and the ATA/FAT16 daemon handshake are still C#. An idle task runs
  only when nothing else is runnable, so halting until the next interrupt is
  enough to keep the timer ISR driving the scheduler. }
procedure Sched_IdleLoopProc; cdecl;
begin
  while True do
  begin
    Arch_EnableInterrupts;
    Arch_Halt;
    Arch_ForceYield;
  end;
end;

procedure Sched_SetIdleLoop(idleLoop: Pointer);
begin
  IdleLoopFn := idleLoop;
end;

function Sched_GetIdleLoop: Pointer;
begin
  if IdleLoopFn <> nil then
    Sched_GetIdleLoop := IdleLoopFn
  else if cb_GetIdleLoop <> nil then
    Sched_GetIdleLoop := TFnGetPtr(cb_GetIdleLoop)()
  else
    Sched_GetIdleLoop := Pointer(@Sched_IdleLoopProc);
end;

{ ── IPC mailbox clearing ────────────────────────────────────────────────── }

procedure Sched_SetIpcQueue(queue: Pointer; maxMessages: Integer);
begin
  IpcQueue      := queue;
  IpcMaxMessages := maxMessages;
end;

{ Mirrors IPC.ClearMailbox: with a published queue this is a direct call into
  ipc.pas; the legacy callback is the fallback for a caller that has not
  published one yet. }
procedure ClearMailbox(threadId: Cardinal);
begin
  if (IpcQueue <> nil) and (IpcMaxMessages > 0) then
    IPC_ClearMailbox(IpcQueue, IpcMaxMessages, threadId)
  else if cb_IpcClearBox <> nil then
    TFnClearMailbox(cb_IpcClearBox)(threadId)
  else
    TermFatal('[!] FATAL: IPC queue not initialized!'#13#10);
end;

{ ── Slot allocation ─────────────────────────────────────────────────────── }

{ Pure scan: the first inactive index, or threadCount when the table can still
  grow, or -1 when it is full. Does not mutate anything. }
function FindFreeSlot(t: PThread; threadCount: Integer): Integer;
var
  i: Integer;
begin
  if (t = nil) or (threadCount < 1) or (threadCount > SCHED_MAX_THREADS) then
  begin
    TermFatal('[!] FATAL: Invalid thread count in GetFreeThreadSlot!'#13#10);
    Result := -1;
    Exit;
  end;
  for i := 1 to threadCount - 1 do
    if t[i].Active = 0 then
    begin
      Result := i;
      Exit;
    end;
  if threadCount < SCHED_MAX_THREADS then Result := threadCount
  else Result := -1;
end;

function Sched_GetFreeThreadSlot: Integer;
begin
  Result := FindFreeSlot(St.Threads, St.ThreadCount);
  { Growing the table is part of the allocation, so publish straight away:
    the APIC walks kstate_ThreadCount without taking our lock. }
  if (Result >= 0) and (Result = St.ThreadCount) then
  begin
    Inc(St.ThreadCount);
    PublishState;
  end;
end;

{ ── Init ────────────────────────────────────────────────────────────────── }

procedure Sched_Init;
var
  i: Integer;
begin
  St.Threads := PThread(Pmm_AllocateContiguousPages(SCHED_THREADS_PAGES));
  if St.Threads = nil then
  begin
    TermFatal('[!] FATAL: Failed to allocate Threads memory!'#13#10);
    Exit;
  end;
  MemSet(St.Threads, 0, SCHED_THREADS_PAGES * 4096);

  St.CurrentIds := PInteger(Pmm_AllocatePage);
  if St.CurrentIds = nil then
  begin
    TermFatal('[!] FATAL: Failed to allocate CurrentThreadIds memory!'#13#10);
    Exit;
  end;
  St.IdleIds := PInteger(Pmm_AllocatePage);
  if St.IdleIds = nil then
  begin
    TermFatal('[!] FATAL: Failed to allocate IdleThreadIds memory!'#13#10);
    Pmm_FreePage(St.CurrentIds);
    Exit;
  end;
  St.DyingIds := PInteger(Pmm_AllocatePage);
  if St.DyingIds = nil then
  begin
    TermFatal('[!] FATAL: Failed to allocate DyingThreadPerCore memory!'#13#10);
    Pmm_FreePage(St.CurrentIds);
    Pmm_FreePage(St.IdleIds);
    Exit;
  end;

  { No thread may be mistaken for thread 0 just because the page read as zero. }
  for i := 0 to SCHED_MAX_CORES - 1 do
  begin
    St.CurrentIds[i] := -1;
    St.IdleIds[i]    := -1;
    St.DyingIds[i]   := -1;
  end;
  St.CurrentIds[0] := 0;
  St.IdleIds[0]    := 0;

  St.Threads[0].Active          := 1;
  St.Threads[0].KernelStackTop  := Hal_BootKernelStackTop;
  St.Threads[0].AddrSpace       := KernelRoot;
  St.Threads[0].UID             := 0;
  St.Threads[0].GID             := 0;
  St.Threads[0].Caps            := CAPS_ALL;
  St.Threads[0].TextColor       := $00FFFFFF;
  St.Threads[0].ParentId        := 0;
  St.Threads[0].ExecutingOnCore := 0;

  { [SCHEDULER RACE FIX] Thread 0 is the fallback task for core 0, so it must
    be flagged exactly like every other idle task. Leaving it at a normal
    priority lets another core's steal pass pick it, and two cores sharing one
    kernel stack destroys the whole context. }
  St.Threads[0].Priority := SCHED_IDLE_PRIORITY;

  St.Threads[0].Name[0] := Ord('K'); St.Threads[0].Name[1] := Ord('E');
  St.Threads[0].Name[2] := Ord('R'); St.Threads[0].Name[3] := Ord('N');
  St.Threads[0].Name[4] := Ord('E'); St.Threads[0].Name[5] := Ord('L');
  St.Threads[0].Name[6] := 0;

  Arch_SaveFPU(@St.Threads[0].FpuState[0]);

  St.ThreadCount := 1;
  St.Ready       := True;
  PublishState;

  Terminal_SetColor_Pas($0000FF00);
  Terminal_Print_Pas(W('[+] Multiverse Scheduler Initialized! Threads Isolated.'#13#10));
end;

{ ── Idle tasks ──────────────────────────────────────────────────────────── }

{ Shared by the state-owning entry point and the legacy shim. }
procedure CreateIdleTaskForCore(var s: TSchedState; coreId: Cardinal); forward;

procedure CreateIdleTaskForCore(var s: TSchedState; coreId: Cardinal);
var
  irq:        Boolean;
  id:         Integer;
  kStackBase: PQWord;
  kStackTop:  PQWord;
  rspValue:   QWord;
  idleAddr:   QWord;
begin
  if coreId >= SCHED_MAX_CORES then
  begin
    TermFatal('[!] FATAL: Invalid core ID in CreateIdleTaskForCore!'#13#10);
    Exit;
  end;

  irq := Sched_AcquireSchedLockSafe;
  id := FindFreeSlot(s.Threads, s.ThreadCount);
  if (id >= 0) and (id = s.ThreadCount) then Inc(s.ThreadCount);
  if (id < 0) or (id >= s.ThreadCount) then
  begin
    TermFatal('[!] FATAL: Invalid thread ID in CreateIdleTaskForCore!'#13#10);
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  s.Threads[id].Active          := 1;
  s.Threads[id].Priority        := SCHED_IDLE_PRIORITY;
  s.Threads[id].ExecutingOnCore := Integer(coreId);
  s.Threads[id].Name[0] := Ord('I'); s.Threads[id].Name[1] := Ord('D');
  s.Threads[id].Name[2] := Ord('L'); s.Threads[id].Name[3] := Ord('E');

  kStackBase := PQWord(Pmm_AllocateContiguousPages(SCHED_STACK_PAGES));
  if kStackBase = nil then
  begin
    TermFatal('[!] FATAL: Failed to allocate kernel stack for idle task!'#13#10);
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;
  kStackTop := kStackBase + SCHED_STACK_SLOTS;
  s.Threads[id].KernelStackTop := QWord(kStackTop);

  { Defensive: the stack top has to be a plausible kernel address. }
  if (QWord(kStackTop) < $10000) or (QWord(kStackTop) >= PhysLimit) then
  begin
    TermFatal('[!] FATAL: Allocated kernel stack invalid in CreateIdleTaskForCore!'#13#10);
    { Preserved from Thread.cs, which frees only the first of the four pages. }
    Pmm_FreePage(kStackBase);
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  idleAddr := QWord(Sched_GetIdleLoop);
  if (idleAddr < 4096) or (not Hal_IsCanonical(idleAddr)) then
  begin
    TermWarn('[WARN] KernelIdleLoop pointer invalid, using fallback'#13#10);
    idleAddr := QWord(Pointer(@Sched_IdleLoopProc));
  end;
  rspValue := Hal_BuildKernelFrame(QWord(kStackTop), idleAddr);

  s.Threads[id].Rsp       := rspValue;
  s.Threads[id].AddrSpace := KernelRoot;

  s.IdleIds[coreId] := id;
  Sched_ReleaseSchedLockSafe(irq);
end;

procedure Sched_CreateIdleTaskForCore(coreId: Cardinal);
begin
  CreateIdleTaskForCore(St, coreId);
  PublishState;
end;

{ ── Context switch ──────────────────────────────────────────────────────── }

{ Debug trace of the last context switches, and an alarm when a saved or
  restored stack pointer is not inside the kernel stack of the thread it is
  filed under. That is what a context saved into the wrong slot looks like. }
const
  TRACE_LEN = 32;

var
  TraceCore:  array[0..TRACE_LEN - 1] of Integer;
  TraceFrom:  array[0..TRACE_LEN - 1] of Integer;
  TraceTo:    array[0..TRACE_LEN - 1] of Integer;
  TraceSaved: array[0..TRACE_LEN - 1] of QWord;
  TraceNext:  array[0..TRACE_LEN - 1] of QWord;
  TraceHead:  Integer = 0;
  AlarmCount: Integer = 0;

procedure TraceSwitch(core: Cardinal; fromId, toId: Integer; saved, nextRsp: QWord);
begin
  TraceCore[TraceHead] := Integer(core);
  TraceFrom[TraceHead] := fromId;
  TraceTo[TraceHead] := toId;
  TraceSaved[TraceHead] := saved;
  TraceNext[TraceHead] := nextRsp;
  TraceHead := (TraceHead + 1) mod TRACE_LEN;
end;

function StackOk(var t: TThread; rsp: QWord): Boolean;
begin
  StackOk := (t.KernelStackTop = 0) or (t.Priority = SCHED_IDLE_PRIORITY) or
    ((rsp <= t.KernelStackTop) and (rsp > t.KernelStackTop - QWord(SCHED_STACK_PAGES) * 4096));
end;

procedure StackAlarm(what: PWord; core: Cardinal; id: Integer; rsp, top: QWord);
var
  k, n: Integer;
begin
  if AlarmCount >= 2 then Exit;
  Inc(AlarmCount);
  Terminal_SetColor_Pas($00FF0000);
  Terminal_Print_Pas(W('[!] SCHED ALARM: '));
  Terminal_Print_Pas(what);
  Terminal_Print_Pas(W(' core '));  Terminal_PrintDec_Pas(core);
  Terminal_Print_Pas(W(' thread ')); Terminal_PrintDec_Pas(QWord(id));
  Terminal_Print_Pas(W(' rsp '));   Terminal_PrintHex_Pas(rsp);
  Terminal_Print_Pas(W(' stack top ')); Terminal_PrintHex_Pas(top);
  Terminal_Print_Pas(W(#13#10'    last switches (core: from -> to, saved, next):'#13#10));
  for k := 0 to TRACE_LEN - 1 do
  begin
    n := (TraceHead + k) mod TRACE_LEN;
    Terminal_Print_Pas(W('    ')); Terminal_PrintDec_Pas(QWord(TraceCore[n]));
    Terminal_Print_Pas(W(': ')); Terminal_PrintDec_Pas(QWord(TraceFrom[n]));
    Terminal_Print_Pas(W(' -> ')); Terminal_PrintDec_Pas(QWord(TraceTo[n]));
    Terminal_Print_Pas(W('  ')); Terminal_PrintHex_Pas(TraceSaved[n]);
    Terminal_Print_Pas(W('  ')); Terminal_PrintHex_Pas(TraceNext[n]);
    Terminal_Print_Pas(W(#13#10));
  end;
end;

function SwitchTask(var s: TSchedState; currentRsp: QWord): QWord;
var
  coreId:       Cardinal;
  current:      Integer;
  zombieId:     Integer;
  bestId:       Integer;
  i, j:         Integer;
  wokeAny:      Byte;
  zombiePml4:   QWord;
  weight:       QWord;
  nextRsp:      QWord;
  nextKStack:   QWord;
  nextPml4:     QWord;
  selected:     Byte;
begin
  if not s.Ready then
  begin
    Result := currentRsp;
    Exit;
  end;
  { Ready implies Sched_Init completed, which is what allocates the per-core
    arrays. The legacy shim can be handed a state that never saw Init. }
  if (s.CurrentIds = nil) or (s.IdleIds = nil) or (s.DyingIds = nil) then
  begin
    Result := currentRsp;
    Exit;
  end;

  coreId := ReadCoreId;
  if coreId >= SCHED_MAX_CORES then
  begin
    TermFatal('[!] FATAL: Invalid core ID in SwitchTask!'#13#10);
    Result := currentRsp;
    Exit;
  end;

  { Reap the zombie this core parked, then sweep any others so simultaneous
    kills cannot leak an address space. Tearing an address space down walks and
    frees hundreds of pages, so the lock is dropped around it — the caller
    re-takes it before touching the table again. }
  if s.DyingIds[coreId] <> -1 then
  begin
    zombieId   := s.DyingIds[coreId];
    zombiePml4 := s.Threads[zombieId].AddrSpace;
    s.Threads[zombieId].Active := 0;
    s.DyingIds[coreId] := -1;
    if (zombiePml4 <> 0) and (zombiePml4 <> KernelRoot) then
    begin
      Arch_UnlockScheduler;
      Hal_DestroyAddressSpace(zombiePml4);
      Arch_LockScheduler;
    end;
  end;

  for i := 0 to s.ThreadCount - 1 do
  begin
    if s.Threads[i].Active = 4 then
    begin
      zombiePml4 := s.Threads[i].AddrSpace;
      s.Threads[i].Active := 0;
      if (zombiePml4 <> 0) and (zombiePml4 <> KernelRoot) then
      begin
        Arch_UnlockScheduler;
        Hal_DestroyAddressSpace(zombiePml4);
        Arch_LockScheduler;
        { Debug: the space just torn down must not leave a live process
          mapping a frame that is now free. }
        if Hal_DebugChecks then
          for j := 1 to s.ThreadCount - 1 do
            if (s.Threads[j].Active in [1, 2, 3]) and (s.Threads[j].AddrSpace <> 0) and
               (s.Threads[j].AddrSpace <> KernelRoot) then
              Hal_DebugAuditSpace(s.Threads[j].AddrSpace, Cardinal(j));
      end;
    end;
  end;

  { An AP core starts with -1, so there may be no previous context to save.
    The index also has to be range-checked: this array is filled in by earlier
    switches, and a stale entry would otherwise be a wild access. }
  current := s.CurrentIds[coreId];
  if (current < 0) or (current >= s.ThreadCount) then current := -1;
  if (current <> -1) and (s.Threads[current].Active <> 0) then
  begin
    if s.Threads[current].Active = 4 then
    begin
      s.DyingIds[coreId] := current;
    end
    else
    begin
      Arch_SaveFPU(@s.Threads[current].FpuState[0]);
      if s.Threads[current].Active = 1 then
      begin
        Inc(s.Threads[current].CpuTicks);
        { Priority 99 marks an idle task; it gets no VRuntime credit. }
        if s.Threads[current].Priority <> SCHED_IDLE_PRIORITY then
        begin
          weight := QWord(s.Threads[current].Priority);
          if weight = 0 then weight := 1;
          Inc(s.Threads[current].VRuntime, weight);
        end;
      end;
      if not StackOk(s.Threads[current], currentRsp) then
        StackAlarm(W('saved context outside the thread stack:'), coreId, current,
          currentRsp, s.Threads[current].KernelStackTop);
      s.Threads[current].Rsp := currentRsp;
    end;
  end;
  if current <> -1 then s.Threads[current].ExecutingOnCore := -1;

  bestId   := -1;
  wokeAny  := 0;
  selected := SelectNextThread_Pas(Pointer(s.Threads), s.ThreadCount, coreId,
    s.SystemTicks, s.IdleIds[coreId], bestId, wokeAny);
  if selected = 0 then
  begin
    { Dispatcher refused; keep the core on the idle task. }
    bestId := s.IdleIds[coreId];
  end;
  { No idle task for this core yet, so there is nothing valid to run. Staying
    put is the only safe answer; indexing the table with -1 would not be. }
  if (bestId < 0) or (bestId >= s.ThreadCount) then
  begin
    Result := currentRsp;
    Exit;
  end;

  s.CurrentIds[coreId]             := bestId;
  s.Threads[bestId].ExecutingOnCore := Integer(coreId);

  nextRsp    := s.Threads[bestId].Rsp;
  nextKStack := s.Threads[bestId].KernelStackTop;
  if not StackOk(s.Threads[bestId], nextRsp) then
    StackAlarm(W('restoring a context outside the thread stack:'), coreId, bestId,
      nextRsp, nextKStack);
  TraceSwitch(coreId, current, bestId, currentRsp, nextRsp);
  nextPml4   := s.Threads[bestId].AddrSpace;

  { The ring-0 entry stack must follow the thread we are switching to. }
  if nextKStack <> 0 then Hal_SetKernelStack(coreId, nextKStack);
  { Only the incoming thread's I/O ports stay open on this core. }
  Hal_LoadIoPorts(coreId, bestId);

  if (nextPml4 = 0) or (not Hal_IsCanonical(nextPml4)) or
     (nextPml4 >= PhysLimit) then
  begin
    nextPml4 := KernelRoot;
    s.Threads[bestId].AddrSpace := nextPml4;
  end;
  Arch_LoadPageTable(nextPml4);

  { No per-thread deferred mappings to process here. }

  Arch_RestoreFPU(@s.Threads[bestId].FpuState[0]);

  Result := nextRsp;
end;

function Sched_SwitchTask(currentRsp: QWord): QWord;
begin
  Arch_LockScheduler;
  Result := SwitchTask(St, currentRsp);
  Arch_UnlockScheduler;
end;

{ Implementation carries no public name: the interface declaration already has
  the one the IFDEF selects. }
function Sched_YieldHandler(currentRsp: QWord): QWord; cdecl;
begin
  Sched_YieldHandler := Sched_SwitchTask(currentRsp);
end;

{ ── Kernel tasks ────────────────────────────────────────────────────────── }

procedure CreateTask(var s: TSchedState; entryPoint: QWord);
var
  coreId:      Cardinal;
  irq:         Boolean;
  id:          Integer;
  stackBase:   PQWord;
  stackTop:    PQWord;
  originalTop: QWord;
  epAddr:      QWord;
begin
  irq := Sched_AcquireSchedLockSafe;
  id := FindFreeSlot(s.Threads, s.ThreadCount);
  if (id >= 0) and (id = s.ThreadCount) then Inc(s.ThreadCount);
  if id = -1 then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  s.Threads[id].Active := 3;

  if s.Threads[id].KernelStackTop = 0 then
  begin
    { Allocate outside the lock: page zeroing under the scheduler lock is a
      prime source of cross-core stalls. }
    Sched_ReleaseSchedLockSafe(irq);
    stackBase := PQWord(Pmm_AllocateContiguousPages(SCHED_STACK_PAGES));
    irq := Sched_AcquireSchedLockSafe;
    if stackBase = nil then
    begin
      TermFatal('[!] FATAL: Failed to allocate kernel stack for task!'#13#10);
      s.Threads[id].Active := 0;
      Sched_ReleaseSchedLockSafe(irq);
      Exit;
    end;
    stackTop := stackBase + SCHED_STACK_SLOTS;
    s.Threads[id].KernelStackTop := QWord(stackTop);
    if kstate_DebugHook <> nil then
    begin
      TDebugHookFn(kstate_DebugHook)(3, QWord(@s.Threads[id]), QWord(stackTop) - QWord(SCHED_STACK_PAGES) * 4096 + 1, QWord(stackTop));
      TDebugHookFn(kstate_DebugHook)(2, 1, QWord(stackTop) - QWord(SCHED_STACK_PAGES) * 4096, QWord(SCHED_STACK_PAGES) * 4096);
    end;
  end
  else
  begin
    { [STACK MANAGEMENT] Recycled stacks are overwritten in place. MemSet on a
      live stack races with the other cores and corrupts them. }
    stackTop := PQWord(s.Threads[id].KernelStackTop);
  end;

  epAddr := entryPoint;
  if (epAddr < 4096) or (not Hal_IsCanonical(epAddr)) then
  begin
    TermWarn('[WARN] Invalid entryPoint in CreateTask, using KernelIdleLoop fallback'#13#10);
    epAddr := QWord(Pointer(@Sched_IdleLoopProc));
  end;
  originalTop := Hal_BuildKernelFrame(QWord(stackTop), epAddr);

  s.Threads[id].Rsp             := originalTop;
  s.Threads[id].AddrSpace       := KernelRoot;
  s.Threads[id].ExecutingOnCore := -1;
  { A priority of 0 (or one left over from the slot's previous owner) is a
    weight of 0: the task's VRuntime would never grow, it would always look
    "least run" and starve every task created after it. Start it level with
    its creator rather than at 0, for the same reason. }
  s.Threads[id].Priority        := SCHED_KERNEL_TASK_PRIORITY;
  coreId := ReadCoreId;
  if (coreId < SCHED_MAX_CORES) and (s.CurrentIds[coreId] >= 0) then
    s.Threads[id].VRuntime := s.Threads[s.CurrentIds[coreId]].VRuntime
  else
    s.Threads[id].VRuntime := 0;
  s.Threads[id].Active          := 1;

  Sched_ReleaseSchedLockSafe(irq);
end;

procedure Sched_CreateTask(entryPoint: QWord);
begin
  CreateTask(St, entryPoint);
  PublishState;
end;

function CreateUserTask(var s: TSchedState; entryPoint, appPml4: QWord;
  isForeground, isJailed, forceRoot: Boolean; grant: QWord; processName: PWord;
  imagePages: Cardinal; priority: Byte): Integer;
var
  irq:           Boolean;
  id:            Integer;
  coreId:        Cardinal;
  currentParent: Integer;
  kStackBase:    PQWord;
  kStackTop:     PQWord;
  stackVirtBase: QWord;
  physPage:      QWord;
  appStackTop:   QWord;
  i:             Integer;
begin
  Result := -1;
  if (entryPoint < 4096) or (not Hal_IsCanonical(entryPoint)) then
  begin
    TermFatal('[!] Scheduler Blocked: Garbage PE EntryPoint! IPC/FAT16 Delivery Failed!'#13#10);
    Terminal_SetColor_Pas($00FFFFFF);
    Exit;
  end;
  if appPml4 = 0 then
  begin
    TermFatal('[!] FATAL: Invalid PML4 in CreateUserTask!'#13#10);
    Terminal_SetColor_Pas($00FFFFFF);
    Exit;
  end;

  irq := Sched_AcquireSchedLockSafe;
  id := FindFreeSlot(s.Threads, s.ThreadCount);
  if (id >= 0) and (id = s.ThreadCount) then Inc(s.ThreadCount);
  if id = -1 then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  s.Threads[id].Active := 3;
  Hal_ClearIoPorts(id);       { the slot may be recycled }
  MemCopy(@s.Threads[id].FpuState[0], @s.Threads[0].FpuState[0], 512);

  coreId        := ReadCoreId;
  currentParent := s.CurrentIds[coreId];

  if s.Threads[id].KernelStackTop = 0 then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    kStackBase := PQWord(Pmm_AllocateContiguousPages(SCHED_STACK_PAGES));
    irq := Sched_AcquireSchedLockSafe;
    if kStackBase = nil then
    begin
      TermFatal('[!] FATAL: Failed to allocate kernel stack for user task!'#13#10);
      Sched_ReleaseSchedLockSafe(irq);
      Exit;
    end;
    kStackTop := kStackBase + SCHED_STACK_SLOTS;
    s.Threads[id].KernelStackTop := QWord(kStackTop);
    if kstate_DebugHook <> nil then
    begin
      TDebugHookFn(kstate_DebugHook)(3, QWord(@s.Threads[id]), QWord(kStackTop) - QWord(SCHED_STACK_PAGES) * 4096 + 1, QWord(kStackTop));
      TDebugHookFn(kstate_DebugHook)(2, 1, QWord(kStackTop) - QWord(SCHED_STACK_PAGES) * 4096, QWord(SCHED_STACK_PAGES) * 4096);
    end;
  end
  else
  begin
    { [STACK MANAGEMENT] Recycled stacks are overwritten in place. }
    kStackTop := PQWord(s.Threads[id].KernelStackTop);
  end;

  stackVirtBase := PRNG_Next_Range($0000600000000000, $0000700000000000) and (not QWord($FFF));

  { Map the ring-3 stack without the lock held, then take it again. }
  Sched_ReleaseSchedLockSafe(irq);
  for i := 0 to 3 do
  begin
    physPage := QWord(Pmm_AllocatePage);
    if physPage = 0 then
    begin
      TermFatal('[!] FATAL: Failed to allocate stack page in CreateUserTask!'#13#10);
      Exit;
    end;
    Hal_MapPageIn(physPage, stackVirtBase + QWord(i * 4096), HAL_MAP_USER_RW, appPml4);
  end;
  irq := Sched_AcquireSchedLockSafe;

  appStackTop := stackVirtBase + $3FF8;

  { A root daemon gets direct port access (x86: IOPL=3 in the frame). }
  s.Threads[id].Rsp := Hal_BuildUserFrame(QWord(kStackTop), entryPoint, appStackTop,
    forceRoot or ((currentParent >= 0) and (s.Threads[currentParent].UID = 0)));
  s.Threads[id].AddrSpace     := appPml4;
  s.Threads[id].IsJailed      := Byte(Ord(isJailed));
  s.Threads[id].IsPhantomDead := 0;
  s.Threads[id].CpuTicks      := 0;
  s.Threads[id].PhysPages     := 5 + imagePages;
  s.Threads[id].VirtPages     := 5 + imagePages;

  s.Threads[id].WaitingOn := 0;
  s.Threads[id].ReplyValue := 0;
  s.Threads[id].Elevated := 0;
  Inc(NextSerial);
  s.Threads[id].Serial := NextSerial;

  { Rights: an explicit grant, or the creator's own. Never more than that. }
  if (grant and CAPS_INHERIT) <> 0 then
  begin
    if currentParent >= 0 then s.Threads[id].Caps := s.Threads[currentParent].Caps
    else s.Threads[id].Caps := 0;
  end
  else
    s.Threads[id].Caps := grant;

  s.Threads[id].AppHeapBase :=
    PRNG_Next_Range($0000700000000000, $0000780000000000) and (not QWord($FFF));
  s.Threads[id].HeapStart := s.Threads[id].AppHeapBase;

  if forceRoot then
  begin
    s.Threads[id].UID := 0;
    s.Threads[id].GID := 0;
  end
  else if currentParent >= 0 then
  begin
    s.Threads[id].UID := s.Threads[currentParent].UID;
    s.Threads[id].GID := s.Threads[currentParent].GID;
  end;

  { Per-process text colour: a single global would let parallel threads on
    different cores overwrite each other's colour. }
  s.Threads[id].TextColor := $00FFFFFF;

  MemCopy(@s.Threads[id].FpuState[0], @s.Threads[0].FpuState[0], 512);

  if processName <> nil then
  begin
    i := 0;
    while (i < 15) and (processName[i] <> 0) do
    begin
      s.Threads[id].Name[i] := Byte(processName[i]);
      Inc(i);
    end;
    s.Threads[id].Name[i]   := 0;
    s.Threads[id].Name[15]  := 0;
  end
  else
  begin
    s.Threads[id].Name[0] := Ord('U'); s.Threads[id].Name[1] := Ord('N');
    s.Threads[id].Name[2] := Ord('K'); s.Threads[id].Name[3] := 0;
  end;

  s.Threads[id].ParentId        := currentParent;
  s.Threads[id].Priority        := priority;
  { currentParent is -1 on a core that has not claimed a thread yet; reading
    Threads[-1] would be a wild access, so leave VRuntime at zero. }
  if currentParent >= 0 then
    s.Threads[id].VRuntime := s.Threads[currentParent].VRuntime;
  s.Threads[id].ExecutingOnCore := -1;

  if isForeground then s.ForegroundTask := id;

  s.Threads[id].Active := 1;
  Result := id;

  Sched_ReleaseSchedLockSafe(irq);
end;

function Sched_CreateUserTask(entryPoint, appPml4: QWord;
  isForeground, isJailed, forceRoot: Boolean; grant: QWord; processName: PWord;
  imagePages: Cardinal; priority: Byte): Integer;
begin
  Result := CreateUserTask(St, entryPoint, appPml4, isForeground, isJailed,
    forceRoot, grant, processName, imagePages, priority);
  PublishState;
end;

{ ── Termination ─────────────────────────────────────────────────────────── }

procedure TerminateTask(var s: TSchedState; id: Integer);
var
  irq:        Boolean;
  coreId:     Cardinal;
  isSelf:     Boolean;
  dyingPml4:  QWord;
begin
  irq := Sched_AcquireSchedLockSafe;

  if (id <= 0) or (id >= s.ThreadCount) or (s.Threads[id].Active = 0) or
     (s.Threads[id].Priority = SCHED_IDLE_PRIORITY) then
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Exit;
  end;

  coreId := ReadCoreId;

  { Never touch a stack another core is running on: wait for it to come home. }
  while (s.Threads[id].ExecutingOnCore <> -1) and
        (s.Threads[id].ExecutingOnCore <> Integer(coreId)) do
  begin
    Sched_ReleaseSchedLockSafe(irq);
    Arch_ForceYield;
    irq := Sched_AcquireSchedLockSafe;
  end;

  if s.ForegroundTask = id then
  begin
    s.ForegroundTask := s.Threads[id].ParentId;
    Terminal_SetColor_Pas($00FFFFFF);
  end;

  { The console server is gone: draw the text ourselves again. }
  if (kstate_ConsoleDaemonId <> 0) and (Cardinal(id) = kstate_ConsoleDaemonId) then
  begin
    kstate_ConsoleDaemonId := 0;
    Terminal_SetSink_Pas(nil, 0);
  end;

  s.Threads[id].UID := 9999;
  s.Threads[id].GID := 9999;
  Hal_ClearIoPorts(id);
  s.Threads[id].AppHeapBase := 0;
  ClearMailbox(Cardinal(id));

  { SharedMemPhys is already freed by Hal_DestroyAddressSpace walking the page
    tables; freeing it again here would be a double free. }
  s.Threads[id].SharedMemPhys := 0;
  s.Threads[id].SharedMemVirt := 0;
  s.Threads[id].Serial := 0;

  isSelf    := (id = s.CurrentIds[coreId]);
  dyingPml4 := 0;

  if (s.Threads[id].AddrSpace <> 0) and (s.Threads[id].AddrSpace <> KernelRoot) then
  begin
    dyingPml4             := s.Threads[id].AddrSpace;
    s.Threads[id].AddrSpace := 0;
    if isSelf then Arch_LoadPageTable(KernelRoot);
  end;

  { Self keeps the zombie flag so nothing else touches its stack; anyone else
    is buried immediately, the record is already zeroed. }
  if isSelf then s.Threads[id].Active := 4
  else s.Threads[id].Active := 0;

  Sched_ReleaseSchedLockSafe(irq);

  if dyingPml4 <> 0 then
  begin
    { No preemption while physical pages are freed, matching the interrupt
      handler paths. }
    Arch_DisableInterrupts;
    Hal_DestroyAddressSpace(dyingPml4);
    Arch_EnableInterrupts;
  end;

  if isSelf then Arch_ForceYield;
end;

procedure Sched_TerminateTask(id: Integer);
begin
  TerminateTask(St, id);
end;

procedure Sched_TerminateCurrentTask;
begin
  TerminateTask(St, Sched_GetCurrentThreadId);
end;

{ ── State accessors ─────────────────────────────────────────────────────── }

function Sched_GetThreads: Pointer;
begin
  Sched_GetThreads := Pointer(St.Threads);
end;

function Sched_GetThreadCount: Integer;
begin
  Sched_GetThreadCount := St.ThreadCount;
end;

function Sched_IsReady: Boolean;
begin
  Sched_IsReady := St.Ready;
end;

procedure Sched_SetReady(v: Boolean);
begin
  St.Ready := v;
end;

function Sched_GetForegroundTask: Integer;
begin
  Sched_GetForegroundTask := St.ForegroundTask;
end;

procedure Sched_SetForegroundTask(v: Integer);
begin
  St.ForegroundTask := v;
end;

function Sched_GetCurrentThreadIds: PInteger;
begin
  Sched_GetCurrentThreadIds := St.CurrentIds;
end;

function Sched_GetIdleThreadIds: PInteger;
begin
  Sched_GetIdleThreadIds := St.IdleIds;
end;

function Sched_GetDyingThreadPerCore: PInteger;
begin
  Sched_GetDyingThreadPerCore := St.DyingIds;
end;

function Sched_GetSystemTicks: QWord;
begin
  Sched_GetSystemTicks := St.SystemTicks;
end;

procedure Sched_SetSystemTicks(ticks: QWord);
begin
  St.SystemTicks := ticks;
end;

function Sched_BumpSystemTicks(delta: QWord): QWord;
begin
  Sched_BumpSystemTicks := Arch_AtomicAdd64(St.SystemTicks, delta);
end;

function Sched_GetCurrentThreadId: Integer;
var
  coreId: Cardinal;
  tid:   Integer;
begin
  if St.CurrentIds = nil then
  begin
    Sched_GetCurrentThreadId := 0;
    Exit;
  end;
  if not Hal_MultiCoreActive then
  begin
    Sched_GetCurrentThreadId := St.CurrentIds[0];
    Exit;
  end;

  coreId := ReadCoreId;
  if coreId >= SCHED_MAX_CORES then
  begin
    Sched_GetCurrentThreadId := 0;
    Exit;
  end;
  tid := St.CurrentIds[coreId];

  { [FIX CVE-2026-008] Every caller indexes the thread table with this, so an
    uninitialised or stale value must answer 0 rather than a wild pointer. }
  if (St.Threads = nil) or (tid < 0) or (tid >= St.ThreadCount) then
  begin
    Sched_GetCurrentThreadId := 0;
    Exit;
  end;
  Sched_GetCurrentThreadId := tid;
end;

{ ── Per-thread field accessors ──────────────────────────────────────────── }

function Sched_GetThreadActive(index: Integer): Byte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Active else Result := 0;
end;

procedure Sched_SetThreadActive(index: Integer; v: Byte);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.Active := v;
end;

function Sched_GetThreadJailed(index: Integer): Byte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.IsJailed else Result := 0;
end;

procedure Sched_SetThreadJailed(index: Integer; v: Byte);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.IsJailed := v;
end;

function Sched_GetThreadPhantomDead(index: Integer): Byte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.IsPhantomDead else Result := 0;
end;

procedure Sched_SetThreadPhantomDead(index: Integer; v: Byte);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.IsPhantomDead := v;
end;

function Sched_GetThreadSerial(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Serial else Result := 0;
end;

function Sched_GetThreadWaitingOn(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.WaitingOn else Result := 0;
end;

procedure Sched_SetThreadWaitingOn(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.WaitingOn := v;
end;

function Sched_GetThreadReply(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.ReplyValue else Result := 0;
end;

procedure Sched_SetThreadReply(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.ReplyValue := v;
end;

function Sched_GetThreadCaps(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Caps else Result := 0;
end;

procedure Sched_SetThreadCaps(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.Caps := v;
end;

function Sched_GetThreadElevated(index: Integer): Byte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Elevated else Result := 0;
end;

procedure Sched_SetThreadElevated(index: Integer; v: Byte);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.Elevated := v;
end;

function Sched_GetThreadUID(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.UID else Result := 0;
end;

procedure Sched_SetThreadUID(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.UID := v;
end;

function Sched_GetThreadGID(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.GID else Result := 0;
end;

procedure Sched_SetThreadGID(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.GID := v;
end;

function Sched_GetThreadParentId(index: Integer): Integer;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.ParentId else Result := -1;
end;

procedure Sched_SetThreadParentId(index: Integer; v: Integer);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.ParentId := v;
end;

function Sched_GetThreadCore(index: Integer): Integer;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.ExecutingOnCore else Result := -1;
end;

procedure Sched_SetThreadCore(index: Integer; v: Integer);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.ExecutingOnCore := v;
end;

function Sched_GetThreadRsp(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Rsp else Result := 0;
end;

procedure Sched_SetThreadRsp(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.Rsp := v;
end;

function Sched_GetThreadKernelStackTop(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.KernelStackTop else Result := 0;
end;

procedure Sched_SetThreadKernelStackTop(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.KernelStackTop := v;
end;

function Sched_GetThreadHeapBase(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.AppHeapBase else Result := 0;
end;

function Sched_GetThreadHeapStart(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.HeapStart else Result := 0;
end;

procedure Sched_SetThreadHeapBase(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.AppHeapBase := v;
end;

function Sched_GetThreadName(index: Integer): PByte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := @t^.Name[0] else Result := nil;
end;

function Sched_GetThreadCpuTicks(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.CpuTicks else Result := 0;
end;

function Sched_GetThreadPhysPages(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.PhysPages else Result := 0;
end;

procedure Sched_SetThreadPhysPages(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.PhysPages := v;
end;

function Sched_GetThreadVirtPages(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.VirtPages else Result := 0;
end;

procedure Sched_SetThreadVirtPages(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.VirtPages := v;
end;

function Sched_GetThreadWakeUpTick(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.WakeUpTick else Result := 0;
end;

procedure Sched_SetThreadWakeUpTick(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.WakeUpTick := v;
end;

function Sched_GetThreadVRuntime(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.VRuntime else Result := 0;
end;

procedure Sched_SetThreadVRuntime(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.VRuntime := v;
end;

function Sched_BumpThreadVRuntime(index: Integer; delta: QWord): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then
    Result := Arch_AtomicAdd64(t^.VRuntime, delta)
  else
    Result := 0;
end;

function Sched_GetThreadPriority(index: Integer): Byte;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.Priority else Result := 0;
end;

procedure Sched_SetThreadPriority(index: Integer; v: Byte);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.Priority := v;
end;

function Sched_GetThreadTextColor(index: Integer): Cardinal;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.TextColor else Result := 0;
end;

procedure Sched_SetThreadTextColor(index: Integer; v: Cardinal);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.TextColor := v;
end;

function Sched_GetThreadAddrSpaceRaw(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.AddrSpace else Result := 0;
end;

function Sched_GetThreadSharedMemPhys(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.SharedMemPhys else Result := 0;
end;

procedure Sched_SetThreadSharedMemPhys(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.SharedMemPhys := v;
end;

function Sched_GetThreadSharedMemVirt(index: Integer): QWord;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := t^.SharedMemVirt else Result := 0;
end;

procedure Sched_SetThreadSharedMemVirt(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.SharedMemVirt := v;
end;

procedure Sched_SetThreadAddrSpace(index: Integer; v: QWord);
var t: PThread;
begin
  if ThreadAt(index, t) then t^.AddrSpace := v;
end;

function Sched_GetThreadFpuState(index: Integer): Pointer;
var t: PThread;
begin
  if ThreadAt(index, t) then Result := @t^.FpuState[0] else Result := nil;
end;

function Sched_GetThreadAddrSpace_Pas(index: Integer): QWord; cdecl;
  public name 'Sched_GetThreadAddrSpace_Pas';
var
  t: PThread;
begin
  Result := 0;
  if index < 0 then Exit;
  if (kstate_Threads = nil) or (index >= kstate_ThreadCount) then Exit;
  t := PThread(kstate_Threads);
  if t[index].Active = 0 then Exit;
  Result := t[index].AddrSpace;
end;

{ ── cdecl exports for the C# glue (src/kernel/Thread.cs) ──────────────────
  Thread.cs keeps only the Thread record layout; every Scheduler.* member
  forwards to one of these. The record layout is shared by offset, never by
  type, so nothing here exposes TThread. }

function Sched_GetThreads_Pas: Pointer; cdecl; public name 'Sched_GetThreads_Pas';
begin
  Sched_GetThreads_Pas := Sched_GetThreads;
end;

function Sched_GetThreadCount_Pas: Integer; cdecl; public name 'Sched_GetThreadCount_Pas';
begin
  Sched_GetThreadCount_Pas := St.ThreadCount;
end;

function Sched_IsReady_Pas: Byte; cdecl; public name 'Sched_IsReady_Pas';
begin
  Sched_IsReady_Pas := Ord(St.Ready);
end;

procedure Sched_SetReady_Pas(v: Byte); cdecl; public name 'Sched_SetReady_Pas';
begin
  St.Ready := v <> 0;
end;

function Sched_GetForegroundTask_Pas: Integer; cdecl; public name 'Sched_GetForegroundTask_Pas';
begin
  Sched_GetForegroundTask_Pas := St.ForegroundTask;
end;

procedure Sched_SetForegroundTask_Pas(v: Integer); cdecl; public name 'Sched_SetForegroundTask_Pas';
begin
  St.ForegroundTask := v;
end;

function Sched_GetCurrentThreadIds_Pas: PInteger; cdecl; public name 'Sched_GetCurrentThreadIds_Pas';
begin
  Sched_GetCurrentThreadIds_Pas := St.CurrentIds;
end;

function Sched_GetIdleThreadIds_Pas: PInteger; cdecl; public name 'Sched_GetIdleThreadIds_Pas';
begin
  Sched_GetIdleThreadIds_Pas := St.IdleIds;
end;

function Sched_GetDyingThreadPerCore_Pas: PInteger; cdecl; public name 'Sched_GetDyingThreadPerCore_Pas';
begin
  Sched_GetDyingThreadPerCore_Pas := St.DyingIds;
end;

function Sched_GetSystemTicks_Pas: QWord; cdecl; public name 'Sched_GetSystemTicks_Pas';
begin
  Sched_GetSystemTicks_Pas := St.SystemTicks;
end;

procedure Sched_SetSystemTicks_Pas(v: QWord); cdecl; public name 'Sched_SetSystemTicks_Pas';
begin
  St.SystemTicks := v;
end;

function Sched_BumpSystemTicks_Pas(delta: QWord): QWord; cdecl; public name 'Sched_BumpSystemTicks_Pas';
begin
  Sched_BumpSystemTicks_Pas := Sched_BumpSystemTicks(delta);
end;

function Sched_GetCurrentThreadId_Pas: Integer; cdecl; public name 'Sched_GetCurrentThreadId_Pas';
begin
  Sched_GetCurrentThreadId_Pas := Sched_GetCurrentThreadId;
end;

procedure Sched_Init_Pas; cdecl; public name 'Sched_Init_Pas';
begin
  Sched_Init;
end;

procedure Sched_SetIdleLoop_Pas(idleLoop: Pointer); cdecl; public name 'Sched_SetIdleLoop_Pas';
begin
  Sched_SetIdleLoop(idleLoop);
end;

procedure Sched_SetIpcQueue_Pas(queue: Pointer; maxMessages: Integer); cdecl; public name 'Sched_SetIpcQueue_Pas';
begin
  Sched_SetIpcQueue(queue, maxMessages);
end;

procedure Sched_CreateIdleTaskForCore_Pas(coreId: Cardinal); cdecl; public name 'Sched_CreateIdleTaskForCore_Pas';
begin
  Sched_CreateIdleTaskForCore(coreId);
end;

function Sched_SwitchTask_Pas(currentRsp: QWord): QWord; cdecl; public name 'Sched_SwitchTask_Pas';
begin
  Sched_SwitchTask_Pas := Sched_SwitchTask(currentRsp);
end;

function Sched_GetFreeThreadSlot_Pas: Integer; cdecl; public name 'Sched_GetFreeThreadSlot_Pas';
begin
  Sched_GetFreeThreadSlot_Pas := Sched_GetFreeThreadSlot;
end;

procedure Sched_CreateTask_Pas(entryPoint: QWord); cdecl; public name 'Sched_CreateTask_Pas';
begin
  Sched_CreateTask(entryPoint);
end;

function Sched_CreateUserTask_Pas(entryPoint, appPml4: QWord;
  isForeground, isJailed, forceRoot: Byte; grant: QWord; processName: PWord;
  imagePages: Cardinal; priority: Byte): Integer; cdecl; public name 'Sched_CreateUserTask_Pas';
begin
  Sched_CreateUserTask_Pas := Sched_CreateUserTask(entryPoint, appPml4,
    isForeground <> 0, isJailed <> 0, forceRoot <> 0, grant, processName,
    imagePages, priority);
end;

procedure Sched_TerminateTask_Pas(id: Integer); cdecl; public name 'Sched_TerminateTask_Pas';
begin
  Sched_TerminateTask(id);
end;

function Sched_AcquireSchedLockSafe_Pas: Byte; cdecl; public name 'Sched_AcquireSchedLockSafe_Pas';
begin
  Sched_AcquireSchedLockSafe_Pas := Ord(Sched_AcquireSchedLockSafe);
end;

procedure Sched_ReleaseSchedLockSafe_Pas(irq: Byte); cdecl; public name 'Sched_ReleaseSchedLockSafe_Pas';
begin
  Sched_ReleaseSchedLockSafe(irq <> 0);
end;

end.
