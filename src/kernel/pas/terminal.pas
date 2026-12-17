{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: Terminal - Framebuffer Text Renderer (Pascal Implementation)
  PURPOSE: Architecture-independent framebuffer rendering. Writes directly
           to a memory-mapped pixel buffer — no x86 instructions needed.
           Serial output and per-thread color are abstracted as callbacks
           so this module is portable to ARM64/RISC-V framebuffers too.
  =========================================================================
}

unit terminal;

{$mode objfpc}
{$h+}
{$M-}

interface

{ Hand the screen to the console server. `base` is a ring: one header page
  (tail written by the server, head by us, dropped count, wake flag) followed
  by `cap` 8-byte entries. While a ring is set nothing is drawn here; the
  serial mirror keeps working. nil takes the screen back (and clears it). }
procedure Terminal_SetSink_Pas(base: Pointer; cap: QWord); cdecl; public name 'Terminal_SetSink_Pas';
{ 1 once if the server has to be woken since the last call. }
function Terminal_TakeWake_Pas: Byte; cdecl; public name 'Terminal_TakeWake_Pas';

{ --- State setters (called from C# Init / EnableShadowBuffer) --- }
procedure Terminal_SetFB_Pas(aFb: Pointer; aWidth, aHeight, aScanLine: Cardinal);
  cdecl; public name 'Terminal_SetFB_Pas';

procedure Terminal_SetBackbuffer_Pas(aBuf: Pointer);
  cdecl; public name 'Terminal_SetBackbuffer_Pas';

procedure Terminal_SetCallbacks_Pas(
    aSerialWriteChar : Pointer;   { procedure(c: Byte) cdecl }
    aGetColor        : Pointer;   { function: Cardinal cdecl }
    aSetColor        : Pointer    { procedure(color: Cardinal) cdecl }
  );
  cdecl; public name 'Terminal_SetCallbacks_Pas';

{ --- Core render API --- }
procedure Terminal_SetColor_Pas(fg: Cardinal);
  cdecl; public name 'Terminal_SetColor_Pas';

procedure Terminal_Clear_Pas(color: Cardinal);
  cdecl; public name 'Terminal_Clear_Pas';

procedure Terminal_DrawChar_Pas(c: Word);
  cdecl; public name 'Terminal_DrawChar_Pas';

procedure Terminal_Print_Pas(str: PWord);
  cdecl; public name 'Terminal_Print_Pas';

procedure Terminal_PrintHex_Pas(val: QWord);
  cdecl; public name 'Terminal_PrintHex_Pas';

procedure Terminal_PrintDec_Pas(val: QWord);
  cdecl; public name 'Terminal_PrintDec_Pas';

procedure Terminal_PrintObfuscated_Pas(encryptedBytes: PByte; length: Integer);
  cdecl; public name 'Terminal_PrintObfuscated_Pas';

procedure Terminal_SyncRect_Pas(startX, startY, rectWidth, rectHeight: Cardinal);
  cdecl; public name 'Terminal_SyncRect_Pas';

procedure Terminal_GetCursor_Pas(out outX, outY: Cardinal);
  cdecl; public name 'Terminal_GetCursor_Pas';

procedure Terminal_SetCursor_Pas(aX, aY: Cardinal);
  cdecl; public name 'Terminal_SetCursor_Pas';

implementation

uses termfont, spinlock, arch_interface;

{ External libc primitives already in libc.pas }
procedure MemSet_Pas(dest: Pointer; value: Byte; count: Cardinal);
  cdecl; external name 'MemSet_Pas';
procedure MemCpy_Pas(dest, src: Pointer; count: Cardinal);
  cdecl; external name 'MemCopy_Pas';

{ ------------------------------------------------------------------ }
{ Module state                                                        }
{ ------------------------------------------------------------------ }
var
  Fb         : PCardinal = nil;   { real framebuffer (BGRA pixels)   }
  Backbuffer : PCardinal = nil;   { shadow buffer (nil = direct mode) }
  FbWidth    : Cardinal  = 0;
  FbHeight   : Cardinal  = 0;
  ScanLine   : Cardinal  = 0;

  CursorX    : Cardinal  = 0;
  CursorY    : Cardinal  = 0;
  BgColor    : Cardinal  = 0;
  BootColor  : Cardinal  = $00FFFFFF;

  { Callbacks — set by C# via Terminal_SetCallbacks_Pas }
  CbSerialWriteChar : procedure(c: Byte); cdecl = nil;
  CbGetColor        : function: Cardinal; cdecl = nil;
  CbSetColor        : procedure(color: Cardinal); cdecl = nil;

{ ------------------------------------------------------------------ }
{ Ring towards the console server                                     }
{ Entry: bits 0-15 character, 16-23 kind (0 char, 1 clear, 2 home),   }
{ 32-55 colour. Header: [0] tail, [1] head, [2] dropped, [3] wake.    }
{ ------------------------------------------------------------------ }
const
  SINK_KIND_CHAR  = 0;
  SINK_KIND_CLEAR = 1;
  SINK_KIND_HOME  = 2;
  SINK_ENTRIES_AT = 512;   { QWords: the header takes one page }

var
  SinkBase : PQWord = nil;
  SinkCap  : QWord = 0;
  SinkHead : QWord = 0;
  SinkLock : Cardinal = 0;
  SinkWake : Boolean = False;

procedure SinkPush(kind: Byte; c: Word; color: Cardinal);
var
  were: Byte;
  tail: QWord;
begin
  were := Spinlock_AcquireSafe_Pas(@SinkLock);
  if SinkBase <> nil then
  begin
    tail := SinkBase[0];            { written by the server: not trusted }
    if SinkHead - tail >= SinkCap then
      Inc(SinkBase[2])
    else
    begin
      SinkBase[SINK_ENTRIES_AT + (SinkHead mod SinkCap)] :=
        QWord(c) or (QWord(kind) shl 16) or (QWord(color and $FFFFFF) shl 32);
      Inc(SinkHead);
      Arch_StoreFence;
      SinkBase[1] := SinkHead;
      if SinkBase[3] = 0 then
      begin
        SinkBase[3] := 1;
        SinkWake := True;
      end;
    end;
  end;
  Spinlock_ReleaseSafe_Pas(@SinkLock, were);
end;

{ ------------------------------------------------------------------ }
{ Helpers                                                             }
{ ------------------------------------------------------------------ }

function GetFgColor: Cardinal; inline;
begin
  if Assigned(CbGetColor) then
    GetFgColor := CbGetColor()
  else
    GetFgColor := BootColor;
end;

procedure SetFgColor(color: Cardinal); inline;
begin
  BootColor := color;           { always update boot fallback }
  if Assigned(CbSetColor) then
    CbSetColor(color);
end;

{ ------------------------------------------------------------------ }
{ SyncRect — flush shadow buffer rectangle to real FB                }
{ ------------------------------------------------------------------ }
procedure DoSyncRect(startX, startY, rectWidth, rectHeight: Cardinal); inline;
var
  y, drawY: Cardinal;
  dest, src: PCardinal;
begin
  if Backbuffer = nil then Exit;
  y := 0;
  while y < rectHeight do
  begin
    drawY := startY + y;
    if drawY >= FbHeight then Break;
    dest := Fb       + (drawY * ScanLine + startX);
    src  := Backbuffer + (drawY * ScanLine + startX);
    MemCpy_Pas(dest, src, rectWidth * 4);
    Inc(y);
  end;
end;

{ ------------------------------------------------------------------ }
{ Scroll — shift framebuffer up by one line height                   }
{ ------------------------------------------------------------------ }
procedure DoScroll; inline;
var
  lineHeight, movePixels, rowPixels, i: Cardinal;
  dest: PCardinal;
begin
  lineHeight := TERM_CHAR_HEIGHT + TERM_LINE_SPACING;
  movePixels := ScanLine * (FbHeight - lineHeight);
  rowPixels  := ScanLine * lineHeight;

  if Backbuffer <> nil then dest := Backbuffer else dest := Fb;

  { Shift pixels up }
  i := 0;
  while i < movePixels do
  begin
    dest[i] := dest[i + rowPixels];
    Inc(i);
  end;

  { Clear last line }
  i := movePixels;
  while i < movePixels + rowPixels do
  begin
    dest[i] := BgColor;
    Inc(i);
  end;

  { Flush shadow buffer to real FB if active }
  if Backbuffer <> nil then
    MemCpy_Pas(Fb, Backbuffer, ScanLine * FbHeight * 4);

  Dec(CursorY, lineHeight);
end;

{ ------------------------------------------------------------------ }
{ DrawCharUnsafe — core glyph renderer, no locking                   }
{ ------------------------------------------------------------------ }
procedure DrawCharUnsafe(c: Word);
var
  lineHeight: Cardinal;
  bitmap: QWord;
  row, col, sy, sx: Integer;
  rowData: Byte;
  drawX, drawY, idx: Cardinal;
  fg: Cardinal;
begin
  if (Fb = nil) or (FbWidth = 0) or (FbHeight = 0) then Exit;

  { Serial output via callback }
  if Assigned(CbSerialWriteChar) then
  begin
    if c = Ord(#10) then CbSerialWriteChar(Ord(#13));
    CbSerialWriteChar(Byte(c));
  end;

  if SinkBase <> nil then
  begin
    SinkPush(SINK_KIND_CHAR, c, GetFgColor);
    Exit;
  end;

  lineHeight := TERM_CHAR_HEIGHT + TERM_LINE_SPACING;
  fg := GetFgColor;

  if c = Ord(#10) then      { \n }
  begin
    CursorX := 0;
    CursorY := CursorY + lineHeight;
  end
  else if c = Ord(#13) then { \r }
  begin
    CursorX := 0;
  end
  else if c = Ord(#8) then  { \b backspace }
  begin
    if CursorX >= TERM_CHAR_WIDTH then
      Dec(CursorX, TERM_CHAR_WIDTH)
    else if CursorY >= lineHeight then
    begin
      Dec(CursorY, lineHeight);
      CursorX := (FbWidth div TERM_CHAR_WIDTH) * TERM_CHAR_WIDTH - TERM_CHAR_WIDTH;
    end;
    { Erase glyph pixels }
    for row := 0 to TERM_CHAR_HEIGHT - 1 do
      for col := 0 to TERM_CHAR_WIDTH - 1 do
      begin
        idx := (CursorY + Cardinal(row)) * ScanLine + (CursorX + Cardinal(col));
        if Backbuffer <> nil then Backbuffer[idx] := BgColor
        else Fb[idx] := BgColor;
      end;
    DoSyncRect(CursorX, CursorY, TERM_CHAR_WIDTH, TERM_CHAR_HEIGHT);
  end
  else
  begin
    bitmap := GetFontBitmap(c);
    for row := 0 to 7 do
    begin
      rowData := Byte((bitmap shr (row * 8)) and $FF);
      for col := 0 to 7 do
      begin
        for sy := 0 to TERM_SCALE - 1 do
          for sx := 0 to TERM_SCALE - 1 do
          begin
            drawX := CursorX + Cardinal(col * TERM_SCALE + sx);
            drawY := CursorY + Cardinal(row * TERM_SCALE + sy);
            if (drawX < FbWidth) and (drawY < FbHeight) then
            begin
              idx := drawY * ScanLine + drawX;
              if ((rowData shr (7 - col)) and 1) = 1 then
              begin
                if Backbuffer <> nil then Backbuffer[idx] := fg
                else Fb[idx] := fg;
              end
              else
              begin
                if Backbuffer <> nil then Backbuffer[idx] := BgColor
                else Fb[idx] := BgColor;
              end;
            end;
          end;
      end;
    end;
    DoSyncRect(CursorX, CursorY, TERM_CHAR_WIDTH, TERM_CHAR_HEIGHT);
    Inc(CursorX, TERM_CHAR_WIDTH);
    if CursorX + TERM_CHAR_WIDTH > FbWidth then
    begin
      CursorX := 0;
      Inc(CursorY, lineHeight);
    end;
  end;

  { Scroll if needed }
  if CursorY + lineHeight > FbHeight then
    DoScroll;
end;

{ ------------------------------------------------------------------ }
{ Exported API                                                        }
{ ------------------------------------------------------------------ }

procedure Terminal_SetFB_Pas(aFb: Pointer; aWidth, aHeight, aScanLine: Cardinal); cdecl;
begin
  Fb       := PCardinal(aFb);
  FbWidth  := aWidth;
  FbHeight := aHeight;
  ScanLine := aScanLine;
end;

procedure Terminal_SetBackbuffer_Pas(aBuf: Pointer); cdecl;
begin
  Backbuffer := PCardinal(aBuf);
end;

procedure Terminal_SetCallbacks_Pas(
    aSerialWriteChar : Pointer;
    aGetColor        : Pointer;
    aSetColor        : Pointer); cdecl;
type
  TSerialWriteChar = procedure(c: Byte); cdecl;
  TGetColor        = function: Cardinal; cdecl;
  TSetColor        = procedure(color: Cardinal); cdecl;
begin
  CbSerialWriteChar := TSerialWriteChar(aSerialWriteChar);
  CbGetColor        := TGetColor(aGetColor);
  CbSetColor        := TSetColor(aSetColor);
end;

procedure Terminal_SetColor_Pas(fg: Cardinal); cdecl;
begin
  SetFgColor(fg);
end;

procedure Terminal_Clear_Pas(color: Cardinal); cdecl;
var
  totalPixels, i: QWord;
  dest: PCardinal;
begin
  BgColor := color;
  if SinkBase <> nil then
  begin
    SinkPush(SINK_KIND_CLEAR, 0, color);
    Exit;
  end;
  if (Fb = nil) or (ScanLine = 0) or (FbHeight = 0) then Exit;
  totalPixels := QWord(ScanLine) * QWord(FbHeight);
  if Backbuffer <> nil then
  begin
    dest := Backbuffer;
    i := 0;
    while i < totalPixels do begin dest[i] := color; Inc(i); end;
    MemCpy_Pas(Fb, Backbuffer, Cardinal(totalPixels * 4));
  end
  else
  begin
    dest := Fb;
    i := 0;
    while i < totalPixels do begin dest[i] := color; Inc(i); end;
  end;
  CursorX := 0;
  CursorY := 0;
end;

procedure Terminal_DrawChar_Pas(c: Word); cdecl;
begin
  { Locking is done in C# ScreenLock wrapper; Pascal just renders }
  DrawCharUnsafe(c);
end;

procedure Terminal_Print_Pas(str: PWord); cdecl;
var
  i: Integer;
begin
  if str = nil then Exit;
  i := 0;
  while str[i] <> 0 do
  begin
    DrawCharUnsafe(str[i]);
    Inc(i);
  end;
end;

procedure Terminal_PrintHex_Pas(val: QWord); cdecl;
const
  HexChars: array[0..15] of Word = (
    Ord('0'),Ord('1'),Ord('2'),Ord('3'),Ord('4'),Ord('5'),Ord('6'),Ord('7'),
    Ord('8'),Ord('9'),Ord('A'),Ord('B'),Ord('C'),Ord('D'),Ord('E'),Ord('F'));
var
  buffer: array[0..18] of Word;
  i: Integer;
begin
  buffer[0]  := Ord('0');
  buffer[1]  := Ord('x');
  buffer[18] := 0;
  for i := 0 to 15 do
    buffer[17 - i] := HexChars[(val shr (i * 4)) and $F];
  Terminal_Print_Pas(@buffer[0]);
end;

procedure Terminal_PrintDec_Pas(val: QWord); cdecl;
var
  buffer: array[0..20] of Word;
  pos: Integer;
begin
  buffer[20] := 0;
  if val = 0 then
  begin
    buffer[19] := Ord('0');
    buffer[20] := 0;
    Terminal_Print_Pas(@buffer[19]);
    Exit;
  end;
  pos := 20;
  while val > 0 do
  begin
    Dec(pos);
    buffer[pos] := Ord('0') + Word(val mod 10);
    val := val div 10;
  end;
  Terminal_Print_Pas(@buffer[pos]);
end;

procedure Terminal_PrintObfuscated_Pas(encryptedBytes: PByte; length: Integer); cdecl;
var
  i: Integer;
  dynamicKey: Byte;
  c: Word;
begin
  if encryptedBytes = nil then Exit;
  if length > 255 then Exit;
  for i := 0 to length - 1 do
  begin
    dynamicKey := Byte((i * 13) + 7);
    c := Word(encryptedBytes[i] xor dynamicKey);
    DrawCharUnsafe(c);
  end;
end;

procedure Terminal_SyncRect_Pas(startX, startY, rectWidth, rectHeight: Cardinal); cdecl;
begin
  DoSyncRect(startX, startY, rectWidth, rectHeight);
end;

procedure Terminal_GetCursor_Pas(out outX, outY: Cardinal); cdecl;
begin
  outX := CursorX;
  outY := CursorY;
end;

procedure Terminal_SetCursor_Pas(aX, aY: Cardinal); cdecl;
begin
  if SinkBase <> nil then
  begin
    if (aX = 0) and (aY = 0) then SinkPush(SINK_KIND_HOME, 0, 0);
    Exit;
  end;
  CursorX := aX;
  CursorY := aY;
end;

procedure Terminal_SetSink_Pas(base: Pointer; cap: QWord); cdecl;
var
  were: Byte;
begin
  were := Spinlock_AcquireSafe_Pas(@SinkLock);
  if (base <> nil) and (cap <> 0) then
  begin
    SinkCap := cap;
    SinkHead := PQWord(base)[1];
    PQWord(base)[0] := SinkHead;     { a new server starts at the present }
    PQWord(base)[3] := 0;
    SinkWake := False;
    SinkBase := PQWord(base);
    Spinlock_ReleaseSafe_Pas(@SinkLock, were);
  end
  else
  begin
    SinkBase := nil;
    SinkWake := False;
    Spinlock_ReleaseSafe_Pas(@SinkLock, were);
    { The server drew straight onto the screen; our copy is stale. }
    Terminal_Clear_Pas(BgColor);
  end;
end;

function Terminal_TakeWake_Pas: Byte; cdecl;
var
  were: Byte;
begin
  were := Spinlock_AcquireSafe_Pas(@SinkLock);
  if SinkWake then Terminal_TakeWake_Pas := 1 else Terminal_TakeWake_Pas := 0;
  SinkWake := False;
  Spinlock_ReleaseSafe_Pas(@SinkLock, were);
end;

end.
