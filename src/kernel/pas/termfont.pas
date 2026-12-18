{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: termfont - the 8x8 text font and the cell geometry. Shared by the
  kernel's boot terminal (terminal.pas) and the console server (console_app).
  =========================================================================
}
unit termfont;

{$mode objfpc}
{$h+}
{$TYPEINFO OFF}
{$M-}

interface

const
  TERM_SCALE        = 2;
  TERM_CHAR_WIDTH   = 8 * TERM_SCALE;   { 16 pixels }
  TERM_CHAR_HEIGHT  = 8 * TERM_SCALE;   { 16 pixels }
  TERM_LINE_SPACING = 2 * TERM_SCALE;   { 4 pixels  }

{ 8x8 bitmap packed as a QWord, one byte per row (top row = least significant). }
function GetFontBitmap(c: Word): QWord;

implementation

function GetFontBitmap(c: Word): QWord;
begin
  if (c < $20) or (c > $7E) then begin GetFontBitmap := 0; Exit; end;
  case c of
    Ord('A'): GetFontBitmap := QWord($0042427E42422418);
    Ord('B'): GetFontBitmap := QWord($0078444478444478);
    Ord('C'): GetFontBitmap := QWord($003C42404040423C);
    Ord('D'): GetFontBitmap := QWord($0078444242424478);
    Ord('E'): GetFontBitmap := QWord($007E40407C40407E);
    Ord('F'): GetFontBitmap := QWord($004040407C40407E);
    Ord('G'): GetFontBitmap := QWord($003C42424E40423C);
    Ord('H'): GetFontBitmap := QWord($004242427E424242);
    Ord('I'): GetFontBitmap := QWord($003C18181818183C);
    Ord('J'): GetFontBitmap := QWord($003048480808081C);
    Ord('K'): GetFontBitmap := QWord($0044485060504844);
    Ord('L'): GetFontBitmap := QWord($007E404040404040);
    Ord('M'): GetFontBitmap := QWord($00424242425A6642);
    Ord('N'): GetFontBitmap := QWord($004242464A526242);
    Ord('O'): GetFontBitmap := QWord($003C42424242423C);
    Ord('P'): GetFontBitmap := QWord($004040407C42427C);
    Ord('Q'): GetFontBitmap := QWord($003A444A4242423C);
    Ord('R'): GetFontBitmap := QWord($004448507C42427C);
    Ord('S'): GetFontBitmap := QWord($003C42023C40423C);
    Ord('T'): GetFontBitmap := QWord($001818181818187E);
    Ord('U'): GetFontBitmap := QWord($003C424242424242);
    Ord('V'): GetFontBitmap := QWord($0018242442424242);
    Ord('W'): GetFontBitmap := QWord($0042665A42424242);
    Ord('X'): GetFontBitmap := QWord($0042241818182442);
    Ord('Y'): GetFontBitmap := QWord($0018181818182442);
    Ord('Z'): GetFontBitmap := QWord($007E40201008047E);
    Ord('a'): GetFontBitmap := QWord($003F423E023C0000);
    Ord('b'): GetFontBitmap := QWord($005C6242625C4040);
    Ord('c'): GetFontBitmap := QWord($003C4240423C0000);
    Ord('d'): GetFontBitmap := QWord($003B4642463A0202);
    Ord('e'): GetFontBitmap := QWord($003C407E423C0000);
    Ord('f'): GetFontBitmap := QWord($001010107C10120C);
    Ord('g'): GetFontBitmap := QWord($3844023E463A0000);
    Ord('h'): GetFontBitmap := QWord($00424242625C4040);
    Ord('i'): GetFontBitmap := QWord($0038101010300010);
    Ord('j'): GetFontBitmap := QWord($38440404040C0004);
    Ord('k'): GetFontBitmap := QWord($0044487048444040);
    Ord('l'): GetFontBitmap := QWord($000C121010101018);
    Ord('m'): GetFontBitmap := QWord($00525252526C0000);
    Ord('n'): GetFontBitmap := QWord($00424242625C0000);
    Ord('o'): GetFontBitmap := QWord($003C4242423C0000);
    Ord('p'): GetFontBitmap := QWord($405C6242625C0000);
    Ord('q'): GetFontBitmap := QWord($023A4642463A0000);
    Ord('r'): GetFontBitmap := QWord($0040404064580000);
    Ord('s'): GetFontBitmap := QWord($003C023C403C0000);
    Ord('t'): GetFontBitmap := QWord($000C121010103C10);
    Ord('u'): GetFontBitmap := QWord($003B464242420000);
    Ord('v'): GetFontBitmap := QWord($0018242442420000);
    Ord('w'): GetFontBitmap := QWord($00245A5A5A420000);
    Ord('x'): GetFontBitmap := QWord($0042241824420000);
    Ord('y'): GetFontBitmap := QWord($3844023E42420000);
    Ord('z'): GetFontBitmap := QWord($007E2010087E0000);
    Ord('0'): GetFontBitmap := QWord($003C4262524A463C);
    Ord('1'): GetFontBitmap := QWord($003E080808083808);
    Ord('2'): GetFontBitmap := QWord($007E40300C02423C);
    Ord('3'): GetFontBitmap := QWord($003C42021C02423C);
    Ord('4'): GetFontBitmap := QWord($0004047E4424140C);
    Ord('5'): GetFontBitmap := QWord($003C4202027C407E);
    Ord('6'): GetFontBitmap := QWord($003C42427C40201C);
    Ord('7'): GetFontBitmap := QWord($001010100804027E);
    Ord('8'): GetFontBitmap := QWord($003C42423C42423C);
    Ord('9'): GetFontBitmap := QWord($003804023E42423C);
    Ord('!'): GetFontBitmap := QWord($0018001818181818);
    Ord('@'): GetFontBitmap := QWord($003C425A56524C38);
    Ord('#'): GetFontBitmap := QWord($00247E24247E2400);
    Ord('$'): GetFontBitmap := QWord($00183E083E143E18);
    Ord('%'): GetFontBitmap := QWord($0046261008646200);
    Ord('^'): GetFontBitmap := QWord($0000000042241800);
    Ord('&'): GetFontBitmap := QWord($003A443A14281020);
    Ord('*'): GetFontBitmap := QWord($0000663CFF3C6600);
    Ord('('): GetFontBitmap := QWord($0008102020100800);
    Ord(')'): GetFontBitmap := QWord($0010080404081000);
    Ord('-'): GetFontBitmap := QWord($000000007E000000);
    Ord('_'): GetFontBitmap := QWord($007E000000000000);
    Ord('='): GetFontBitmap := QWord($0000007E007E0000);
    Ord('+'): GetFontBitmap := QWord($000018187E181800);
    Ord('['): GetFontBitmap := QWord($003C202020203C00);
    Ord(']'): GetFontBitmap := QWord($003C040404043C00);
    Ord('{'): GetFontBitmap := QWord($000E1030100E0000);
    Ord('}'): GetFontBitmap := QWord($0070080C08700000);
    Ord('\'): GetFontBitmap := QWord($0004081020400000);
    Ord('|'): GetFontBitmap := QWord($0018181818181800);
    Ord(';'): GetFontBitmap := QWord($2010100010100000);
    Ord(':'): GetFontBitmap := QWord($0000101000101000);
    Ord(''''): GetFontBitmap := QWord($0000000000081030);
    Ord('"'): GetFontBitmap := QWord($0000000000242466);
    Ord(','): GetFontBitmap := QWord($2010100000000000);
    Ord('<'): GetFontBitmap := QWord($0008102040201008);
    Ord('.'): GetFontBitmap := QWord($0000101000000000);
    Ord('>'): GetFontBitmap := QWord($0010080402040810);
    Ord('/'): GetFontBitmap := QWord($0040201008040000);
    Ord('?'): GetFontBitmap := QWord($0018001804443800);
    Ord('`'): GetFontBitmap := QWord($0000000000201008);
    Ord('~'): GetFontBitmap := QWord($00000000324C0000);
    Ord(' '): GetFontBitmap := QWord($0000000000000000);
  else
    GetFontBitmap := 0;
  end;
end;

end.
