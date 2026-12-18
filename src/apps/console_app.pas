{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: console_app - the console server. It owns the text screen.

  The kernel keeps the serial log and draws the boot messages itself. Once
  this server attaches (syscall 117) the kernel stops drawing and instead
  appends every character, with its colour, to a ring both sides can see.
  This server maps the framebuffer, reads the ring and draws: font, cursor,
  line wrap, scrolling and clearing all live here.

  Ring layout (see terminal.pas): one header page, then 8-byte entries.
    header: [0] tail (ours), [1] head (kernel), [2] dropped, [3] wake flag
    entry : bits 0-15 character, 16-23 kind, 32-55 colour
    kinds : 0 character, 1 clear (colour = background), 2 cursor home

  Before sleeping we clear the wake flag and look again, so a character that
  arrives in between either shows up in that look or wakes us.

  If this server dies the kernel takes the screen back and clears it.
  =========================================================================
}
unit console_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, termfont;

const
  ENTRIES_AT = 512;
  KIND_CHAR  = 0;
  KIND_CLEAR = 1;
  KIND_HOME  = 2;
  MAX_BACKBUFFER_PAGES = 1024;   { what one AllocMem may ask for }

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

var
  Ring: PQWord;
  RingCap: QWord;
  Fb, Back: PCardinal;          { Back = nil: draw straight onto the screen }
  Width, Height, ScanLine: Cardinal;
  CursorX, CursorY: Cardinal;
  BgColor: Cardinal;
  Tail: QWord;

function RingHead: QWord;
begin
  RingHead := Ring[1];
end;

{ Where glyphs are composed. }
function Canvas: PCardinal;
begin
  if Back <> nil then Canvas := Back else Canvas := Fb;
end;

procedure SyncRect(x, y, w, h: Cardinal);
var
  row: Cardinal;
  i: Cardinal;
begin
  if Back = nil then Exit;
  row := 0;
  while row < h do
  begin
    if y + row >= Height then Break;
    for i := 0 to w - 1 do
      Fb[(y + row) * ScanLine + x + i] := Back[(y + row) * ScanLine + x + i];
    Inc(row);
  end;
end;

procedure Fill(color: Cardinal);
var
  i, total: QWord;
  c: PCardinal;
begin
  total := QWord(ScanLine) * Height;
  c := Canvas;
  i := 0;
  while i < total do begin c[i] := color; Inc(i); end;
  if Back <> nil then
  begin
    i := 0;
    while i < total do begin Fb[i] := color; Inc(i); end;
  end;
end;

procedure Scroll;
var
  lineHeight, movePixels, rowPixels: QWord;
  i: QWord;
  c: PCardinal;
begin
  lineHeight := TERM_CHAR_HEIGHT + TERM_LINE_SPACING;
  movePixels := QWord(ScanLine) * (Height - lineHeight);
  rowPixels := QWord(ScanLine) * lineHeight;
  c := Canvas;
  i := 0;
  while i < movePixels do begin c[i] := c[i + rowPixels]; Inc(i); end;
  i := movePixels;
  while i < movePixels + rowPixels do begin c[i] := BgColor; Inc(i); end;
  if Back <> nil then
  begin
    i := 0;
    while i < QWord(ScanLine) * Height do begin Fb[i] := Back[i]; Inc(i); end;
  end;
  Dec(CursorY, lineHeight);
end;

procedure DrawChar(ch: Word; fg: Cardinal);
var
  lineHeight: Cardinal;
  bitmap: QWord;
  row, col, sy, sx: Integer;
  rowData: Byte;
  drawX, drawY: Cardinal;
  c: PCardinal;
begin
  lineHeight := TERM_CHAR_HEIGHT + TERM_LINE_SPACING;
  c := Canvas;

  if ch = 10 then
  begin
    CursorX := 0;
    Inc(CursorY, lineHeight);
  end
  else if ch = 13 then
    CursorX := 0
  else if ch = 8 then
  begin
    if CursorX >= TERM_CHAR_WIDTH then
      Dec(CursorX, TERM_CHAR_WIDTH)
    else if CursorY >= lineHeight then
    begin
      Dec(CursorY, lineHeight);
      CursorX := (Width div TERM_CHAR_WIDTH) * TERM_CHAR_WIDTH - TERM_CHAR_WIDTH;
    end;
    for row := 0 to TERM_CHAR_HEIGHT - 1 do
      for col := 0 to TERM_CHAR_WIDTH - 1 do
        c[(CursorY + Cardinal(row)) * ScanLine + CursorX + Cardinal(col)] := BgColor;
    SyncRect(CursorX, CursorY, TERM_CHAR_WIDTH, TERM_CHAR_HEIGHT);
  end
  else
  begin
    bitmap := GetFontBitmap(ch);
    for row := 0 to 7 do
    begin
      rowData := Byte((bitmap shr (row * 8)) and $FF);
      for col := 0 to 7 do
        for sy := 0 to TERM_SCALE - 1 do
          for sx := 0 to TERM_SCALE - 1 do
          begin
            drawX := CursorX + Cardinal(col * TERM_SCALE + sx);
            drawY := CursorY + Cardinal(row * TERM_SCALE + sy);
            if (drawX < Width) and (drawY < Height) then
            begin
              if ((rowData shr (7 - col)) and 1) = 1 then
                c[drawY * ScanLine + drawX] := fg
              else
                c[drawY * ScanLine + drawX] := BgColor;
            end;
          end;
    end;
    SyncRect(CursorX, CursorY, TERM_CHAR_WIDTH, TERM_CHAR_HEIGHT);
    Inc(CursorX, TERM_CHAR_WIDTH);
    if CursorX + TERM_CHAR_WIDTH > Width then
    begin
      CursorX := 0;
      Inc(CursorY, lineHeight);
    end;
  end;

  if CursorY + lineHeight > Height then Scroll;
end;

procedure Handle(e: QWord);
var
  kind: Byte;
  color: Cardinal;
begin
  kind := Byte((e shr 16) and $FF);
  color := Cardinal((e shr 32) and $FFFFFF);
  case kind of
    KIND_CHAR:  DrawChar(Word(e and $FFFF), color);
    KIND_CLEAR: begin BgColor := color; Fill(color); CursorX := 0; CursorY := 0; end;
    KIND_HOME:  begin CursorX := 0; CursorY := 0; end;
  end;
end;

procedure Drain;
var
  n: Cardinal;
begin
  n := 0;
  while Tail < RingHead do
  begin
    Handle(Ring[ENTRIES_AT + (Tail mod RingCap)]);
    Inc(Tail);
    Inc(n);
    if (n and 255) = 0 then Ring[0] := Tail;   { give the space back as we go }
  end;
  Ring[0] := Tail;
end;

procedure TakeScreen;
var
  w, h, sl, cur: QWord;
  pages, i, total: QWord;
begin
  Fb := PCardinal(App_RequestFramebuffer);
  if Fb = nil then App_Exit;
  App_GetScreenInfo(w, h, sl);
  Width := Cardinal(w); Height := Cardinal(h); ScanLine := Cardinal(sl);
  if (Width = 0) or (Height = 0) or (ScanLine = 0) then App_Exit;

  { A copy in RAM makes scrolling cheap; without one we scroll in place. }
  Back := nil;
  total := QWord(ScanLine) * Height;
  pages := (total * 4 + 4095) div 4096;
  if pages <= MAX_BACKBUFFER_PAGES then
  begin
    Back := PCardinal(App_AllocMem(pages));
    if Back <> nil then
      for i := 0 to total - 1 do Back[i] := Fb[i];
  end;

  BgColor := $00111111;
  Ring := PQWord(App_ConsoleAttach(cur));
  if Ring = nil then App_Exit;
  RingCap := 64 * 512;
  CursorX := Cardinal(cur and $FFFFFFFF);
  CursorY := Cardinal(cur shr 32);
  Tail := Ring[0];
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
begin
  AppApi_Init;
  TakeScreen;
  while True do
  begin
    Ring[3] := 0;
    Drain;
    if RingHead = Tail then
    begin
      App_WaitIPC;
      while App_ReceiveIPC(@m) = 1 do ;   { the wake-up message carries nothing }
    end;
  end;
end;

end.
