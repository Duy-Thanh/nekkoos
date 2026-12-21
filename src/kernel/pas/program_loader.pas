{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: program_loader - start a user program from a file image.

  Programs are static ELF64 on every architecture (elf_loader). Callers
  (kernel boot, the internal shell's `run`, logout, sudo) hand over the raw
  file as read into a kernel heap buffer.
  =========================================================================
}
unit program_loader;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ True when `raw` (size bytes) is a program this architecture can run. }
function Program_IsRunnable(raw: PByte; size: Cardinal): Boolean;

{ Start it as a user thread named `name`. Returns the thread id or -1. Takes
  ownership of `raw`: it is freed whether or not the program starts. }
function Program_LoadAndRun(raw: PByte; size: Cardinal; runInBackground, isJailed,
  forceRoot: Boolean; grant: QWord; name: PWord; priority: Byte): Integer;

implementation

uses arch_hal, elf_loader, kheap, console, kstring;

function Program_IsRunnable(raw: PByte; size: Cardinal): Boolean;
begin
  Program_IsRunnable := (raw <> nil) and (size >= 20) and
    (raw[0] = $7F) and (raw[1] = Ord('E')) and (raw[2] = Ord('L')) and
    (raw[3] = Ord('F')) and
    ((Word(raw[18]) or (Word(raw[19]) shl 8)) = Hal_ElfMachine);
end;

function Program_LoadAndRun(raw: PByte; size: Cardinal; runInBackground, isJailed,
  forceRoot: Boolean; grant: QWord; name: PWord; priority: Byte): Integer;
begin
  Program_LoadAndRun := -1;
  if raw = nil then Exit;
  if Program_IsRunnable(raw, size) then
  begin
    Program_LoadAndRun := ElfLoader_Spawn(raw, size, runInBackground, isJailed,
      forceRoot, grant, name, priority);
    if Program_LoadAndRun >= 0 then Con_Print(W('[+] Process Started!'#13#10));
  end;
  Kheap_Release(raw);
end;

end.
