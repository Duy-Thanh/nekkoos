{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: pci - legacy PCI configuration-space access (ports 0xCF8/0xCFC).
  PORTED FROM: src/drivers/x86-legacy/PCI.cs.

  x86 legacy mechanism #1: write an address to 0xCF8, read or write the
  dword at 0xCFC. The two accesses have to be atomic with respect to every
  other core, hence the lock.
  =========================================================================
}
unit pci;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ Clear Bus Master Enable on every device that is not a bridge or a display
  adapter. Stops a device DMAing into memory the kernel is about to reuse
  while it boots. }
procedure Pci_DisableAllBusMastering;

implementation

uses arch_interface;

const
  PCI_CONFIG_ADDRESS = $CF8;
  PCI_CONFIG_DATA    = $CFC;
  PCI_ENABLE_BIT     = $80000000;

  CLASS_BRIDGE  = $06;
  CLASS_DISPLAY = $03;

procedure Pci_DisableAllBusMastering;
var
  bus, slot, func: Word;
  address, classInfo, cmd: Cardinal;
  baseClass: Cardinal;
begin
  for bus := 0 to 255 do
    for slot := 0 to 31 do
    begin
      { Function 0 decides whether the slot is populated at all. }
      Arch_WritePort32(PCI_CONFIG_ADDRESS,
        (Cardinal(bus) shl 16) or (Cardinal(slot) shl 11) or PCI_ENABLE_BIT);
      Arch_FullFence;
      if (Arch_ReadPort32(PCI_CONFIG_DATA) and $FFFF) = $FFFF then Continue;

      for func := 0 to 7 do
      begin
        address := (Cardinal(bus) shl 16) or (Cardinal(slot) shl 11) or
                   (Cardinal(func) shl 8) or PCI_ENABLE_BIT;
        Arch_WritePort32(PCI_CONFIG_ADDRESS, address);
        Arch_FullFence;

        if (Arch_ReadPort32(PCI_CONFIG_DATA) and $FFFF) = $FFFF then Continue;

        Arch_WritePort32(PCI_CONFIG_ADDRESS, address or $08);
        Arch_FullFence;
        classInfo := Arch_ReadPort32(PCI_CONFIG_DATA);
        baseClass := (classInfo shr 24) and $FF;

        if (baseClass <> CLASS_BRIDGE) and (baseClass <> CLASS_DISPLAY) then
        begin
          Arch_WritePort32(PCI_CONFIG_ADDRESS, address or $04);
          Arch_FullFence;
          cmd := Arch_ReadPort32(PCI_CONFIG_DATA);

          if (cmd and $00000004) <> 0 then
          begin
            cmd := cmd and (not Cardinal($00000004));
            Arch_WritePort32(PCI_CONFIG_ADDRESS, address or $04);
            Arch_FullFence;
            Arch_WritePort32(PCI_CONFIG_DATA, cmd);
          end;
        end;
      end;
    end;
end;

procedure Pci_DisableAllBusMastering_Pas; cdecl; public name 'Pci_DisableAllBusMastering_Pas';
begin
  Pci_DisableAllBusMastering;
end;

end.
