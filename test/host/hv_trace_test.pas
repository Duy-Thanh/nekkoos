program hv_trace_test;
{$mode objfpc}{$H-}
uses SysUtils, hv_trace;
var fails: Integer = 0; m: PByte; i: Integer; t, rip, arg: QWord; c, r: Word;
procedure Check(c: Boolean; const s: string); begin if not c then begin Inc(fails); WriteLn('FAIL: ', s); end; end;
begin
  GetMem(m, 32 * 8);
  Trace_Init(m, 32 * 8);
  Check(Trace_Capacity = 8, 'capacity');
  Check(not Trace_Get(0, t, c, r, rip, arg), 'empty');
  for i := 1 to 5 do Trace_Add(i * 10, 1, 30 + i, $1000 + i, i);
  Check(Trace_Get(0, t, c, r, rip, arg) and (t = 50) and (r = 35) and (rip = $1005) and (arg = 5) and (c = 1), 'newest');
  Check(Trace_Get(4, t, c, r, rip, arg) and (t = 10), 'oldest of 5');
  Check(not Trace_Get(5, t, c, r, rip, arg), 'beyond count');
  for i := 6 to 20 do Trace_Add(i * 10, 0, 7, i, 0);
  Check(Trace_Count = 20, 'total counts overwritten');
  Check(Trace_Get(0, t, c, r, rip, arg) and (t = 200), 'newest after wrap');
  Check(Trace_Get(7, t, c, r, rip, arg) and (t = 130), 'oldest kept after wrap');
  Check(not Trace_Get(8, t, c, r, rip, arg), 'overwritten not returned');
  if fails = 0 then WriteLn('TRACE ALL PASS') else Halt(1);
end.
