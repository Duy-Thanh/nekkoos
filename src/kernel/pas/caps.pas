{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: caps - the rights a thread can hold.

  Every thread carries a 64-bit mask of capabilities. A privileged system
  call checks for the one right it needs, never for UID 0: the UID only
  decides what a file's permission bits allow. A daemon is started with just
  the rights its job requires, a child inherits its parent's rights and can
  never gain any, and a thread may drop rights it no longer needs (syscall 104).
  Setting a non-zero UID drops everything.
  =========================================================================
}
unit caps;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

const
  CAP_IOPORT       = QWord($0001);   { syscall 7: be granted I/O ports }
  CAP_MMIO         = QWord($0002);   { syscall 12: map physical memory }
  CAP_DMA          = QWord($0004);   { syscall 102: DMA buffers }
  CAP_FRAMEBUFFER  = QWord($0008);   { syscalls 50, 52: framebuffer }
  CAP_POWER        = QWord($0010);   { shutdown / reboot from the shell }
  CAP_HWINFO       = QWord($0020);   { syscall 13: report discovered hardware }
  CAP_PROCINFO     = QWord($0040);   { syscall 10: inspect other processes }
  CAP_BIGMEM       = QWord($0080);   { syscall 6: more than 256 pages at once }
  CAP_SPAWN_DAEMON = QWord($0100);   { start a background program }
  CAP_IPC_PRIV     = QWord($0200);   { send kill / shutdown / reboot messages }
  CAP_ATA_RAW      = QWord($0400);   { talk to the ATA daemon }

  CAP_AUTHORITY    = QWord($0800);   { raise another thread to root (auth server only) }

  CAP_KILL         = QWord($1000);   { terminate another thread (power server only) }

  CAP_CONSOLE      = QWord($2000);   { syscall 117: take over the text screen (console server only) }

  { Deliberately NOT part of CAPS_ALL: only the auth server is spawned with it. }
  CAPS_ALL         = QWord($07FF);
  { Passed where a mask is expected: "give the child its parent's rights". }
  CAPS_INHERIT     = QWord($8000000000000000);

implementation

end.
