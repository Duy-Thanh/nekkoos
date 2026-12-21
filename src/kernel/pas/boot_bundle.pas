{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: boot_bundle - the first servers, delivered in RAM by the loader.

  The loader reads BUNDLE.BIN from the boot volume and passes its address.
  The kernel then starts the early servers (ACPI, ATA, FAT16, mouse, login)
  from memory instead of reading them through its own FAT16 driver.

  Trust: the loader verifies the RSA signature of Kernel.exe, and the
  SHA-256 of the bundle is patched into Kernel.exe before it is signed
  (scripts/make_bundle.py). Bundle_Init recomputes it, so a bundle that was
  swapped or damaged on disk is refused.

  Layout: "NKBN", u32 count, then count entries { name[16], u32 offset,
  u32 size, 8 bytes pad } of 32 bytes, then the files.
  =========================================================================
}
unit boot_bundle;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

{ Register the bundle the loader passed (size 0 = none). False if one was
  passed but does not match the digest inside the kernel image. }
function Bundle_Init(base, size: QWord): Boolean;

{ True once a verified bundle is registered. }
function Bundle_Present: Boolean;

{ A heap copy of the named file (the caller, or Program_LoadAndRun, frees
  it), or nil. `name` is UTF-16, matched case-insensitively. }
function Bundle_Load(name: PWord; outSize: PCardinal): PByte;

implementation

uses kheap, libc, kerncrypto;

var
  { Overwritten in Kernel.exe by scripts/make_bundle.py: must stay exactly
    32 characters and appear only once in the image. }
  BundleDigest: array[0..31] of Char = 'NEKKOOS-BUNDLE-DIGEST-PLACEHOLDR';
  BundleBase: PByte = nil;
  BundleSize: QWord = 0;

function Upper(c: Byte): Byte;
begin
  if (c >= Ord('a')) and (c <= Ord('z')) then Upper := c - 32 else Upper := c;
end;

function Bundle_Init(base, size: QWord): Boolean;
var
  hash: array[0..31] of Byte;
  i: Integer;
begin
  Bundle_Init := True;
  BundleBase := nil;
  BundleSize := 0;
  if (base = 0) or (size < 8) then Exit;

  SHA256_Compute(PByte(base), size, @hash[0]);
  for i := 0 to 31 do
    if hash[i] <> Byte(BundleDigest[i]) then
    begin
      Bundle_Init := False;
      Exit;
    end;
  if (PCardinal(base)^ <> $4E424B4E) then      { "NKBN" little endian }
  begin
    Bundle_Init := False;
    Exit;
  end;
  BundleBase := PByte(base);
  BundleSize := size;
end;

function Bundle_Present: Boolean;
begin
  Bundle_Present := BundleBase <> nil;
end;

function Bundle_Load(name: PWord; outSize: PCardinal): PByte;
var
  count, i, k: Cardinal;
  e: PByte;
  off, sz: Cardinal;
  same: Boolean;
  copy: PByte;
begin
  Bundle_Load := nil;
  if (BundleBase = nil) or (name = nil) then Exit;
  count := PCardinal(BundleBase + 4)^;
  if (count > 64) or (8 + QWord(count) * 32 > BundleSize) then Exit;
  for i := 0 to count - 1 do
  begin
    e := BundleBase + 8 + i * 32;
    same := True;
    for k := 0 to 15 do
    begin
      if (name[k] > 255) or (Upper(Byte(name[k])) <> Upper(e[k])) then begin same := False; Break; end;
      if name[k] = 0 then Break;
    end;
    if not same then Continue;
    off := PCardinal(e + 16)^;
    sz := PCardinal(e + 20)^;
    if (QWord(off) + sz > BundleSize) or (sz = 0) then Exit;
    copy := PByte(Kheap_Alloc(sz, 1, False));
    if copy = nil then Exit;
    MemCopy(copy, BundleBase + off, sz);
    if outSize <> nil then outSize^ := sz;
    Bundle_Load := copy;
    Exit;
  end;
end;

end.
