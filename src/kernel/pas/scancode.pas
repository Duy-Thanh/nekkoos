{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: scancode - PS/2 set-1 scancode to character, with modifier state.

  Pure logic, no hardware access. Compiled into two places that need the same
  table: the keyboard server (kbd_app.pas, Ring 3) and the kernel's boot-time
  platform key prompt (hardware_checks.pas), which runs before any program.
  =========================================================================
}
unit scancode;
{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

{ Translate one scancode (set 1). Returns 0 for modifiers, key releases and
  anything unmapped. Shift and Caps Lock are tracked between calls. }
function Kbd_ProcessScanCode(sc: Byte): Word;

implementation

var
  LeftShift: Boolean = False;
  RightShift: Boolean = False;
  CapsLock: Boolean = False;

function Pick(cond: Boolean; a, b: Char): Word; inline;
begin
  if cond then Pick := Ord(a) else Pick := Ord(b);
end;

function Kbd_ProcessScanCode(sc: Byte): Word;
var
  isBreak, shift, upper: Boolean;
  makeCode: Byte;
begin
  isBreak := (sc and $80) <> 0;
  makeCode := sc and $7F;

  Kbd_ProcessScanCode := 0;

  if makeCode = $2A then begin LeftShift := not isBreak; Exit; end;
  if makeCode = $36 then begin RightShift := not isBreak; Exit; end;
  if (makeCode = $3A) and (not isBreak) then begin CapsLock := not CapsLock; Exit; end;

  if isBreak then Exit;

  shift := LeftShift or RightShift;
  { Caps on plus Shift held gives lower case. }
  upper := CapsLock xor shift;

  case makeCode of
    $29: Kbd_ProcessScanCode := Pick(shift, '~', '`');
    $02: Kbd_ProcessScanCode := Pick(shift, '!', '1');
    $03: Kbd_ProcessScanCode := Pick(shift, '@', '2');
    $04: Kbd_ProcessScanCode := Pick(shift, '#', '3');
    $05: Kbd_ProcessScanCode := Pick(shift, '$', '4');
    $06: Kbd_ProcessScanCode := Pick(shift, '%', '5');
    $07: Kbd_ProcessScanCode := Pick(shift, '^', '6');
    $08: Kbd_ProcessScanCode := Pick(shift, '&', '7');
    $09: Kbd_ProcessScanCode := Pick(shift, '*', '8');
    $0A: Kbd_ProcessScanCode := Pick(shift, '(', '9');
    $0B: Kbd_ProcessScanCode := Pick(shift, ')', '0');
    $0C: Kbd_ProcessScanCode := Pick(shift, '_', '-');
    $0D: Kbd_ProcessScanCode := Pick(shift, '+', '=');
    $0E: Kbd_ProcessScanCode := 8;      { backspace }
    $0F: Kbd_ProcessScanCode := 9;      { tab }

    $10: Kbd_ProcessScanCode := Pick(upper, 'Q', 'q');
    $11: Kbd_ProcessScanCode := Pick(upper, 'W', 'w');
    $12: Kbd_ProcessScanCode := Pick(upper, 'E', 'e');
    $13: Kbd_ProcessScanCode := Pick(upper, 'R', 'r');
    $14: Kbd_ProcessScanCode := Pick(upper, 'T', 't');
    $15: Kbd_ProcessScanCode := Pick(upper, 'Y', 'y');
    $16: Kbd_ProcessScanCode := Pick(upper, 'U', 'u');
    $17: Kbd_ProcessScanCode := Pick(upper, 'I', 'i');
    $18: Kbd_ProcessScanCode := Pick(upper, 'O', 'o');
    $19: Kbd_ProcessScanCode := Pick(upper, 'P', 'p');
    $1A: Kbd_ProcessScanCode := Pick(shift, '{', '[');
    $1B: Kbd_ProcessScanCode := Pick(shift, '}', ']');
    $1C: Kbd_ProcessScanCode := 10;     { enter }

    $1E: Kbd_ProcessScanCode := Pick(upper, 'A', 'a');
    $1F: Kbd_ProcessScanCode := Pick(upper, 'S', 's');
    $20: Kbd_ProcessScanCode := Pick(upper, 'D', 'd');
    $21: Kbd_ProcessScanCode := Pick(upper, 'F', 'f');
    $22: Kbd_ProcessScanCode := Pick(upper, 'G', 'g');
    $23: Kbd_ProcessScanCode := Pick(upper, 'H', 'h');
    $24: Kbd_ProcessScanCode := Pick(upper, 'J', 'j');
    $25: Kbd_ProcessScanCode := Pick(upper, 'K', 'k');
    $26: Kbd_ProcessScanCode := Pick(upper, 'L', 'l');
    $27: Kbd_ProcessScanCode := Pick(shift, ':', ';');
    $28: Kbd_ProcessScanCode := Pick(shift, '"', '''');

    $2B: Kbd_ProcessScanCode := Pick(shift, '|', '\');
    $2C: Kbd_ProcessScanCode := Pick(upper, 'Z', 'z');
    $2D: Kbd_ProcessScanCode := Pick(upper, 'X', 'x');
    $2E: Kbd_ProcessScanCode := Pick(upper, 'C', 'c');
    $2F: Kbd_ProcessScanCode := Pick(upper, 'V', 'v');
    $30: Kbd_ProcessScanCode := Pick(upper, 'B', 'b');
    $31: Kbd_ProcessScanCode := Pick(upper, 'N', 'n');
    $32: Kbd_ProcessScanCode := Pick(upper, 'M', 'm');
    $33: Kbd_ProcessScanCode := Pick(shift, '<', ',');
    $34: Kbd_ProcessScanCode := Pick(shift, '>', '.');
    $35: Kbd_ProcessScanCode := Pick(shift, '?', '/');
    $39: Kbd_ProcessScanCode := 32;     { space }
  end;
end;

end.
