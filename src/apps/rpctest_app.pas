{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: rpctest_app - a tiny server for testing synchronous IPC.

  Start it with `daemon rpctest.exe`. It answers every call of type $7001
  with payload * 2 + 1, except payload 999, which it swallows so that the
  caller's timeout can be tested. See isotest.exe key 'r'.
  =========================================================================
}
unit rpctest_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, kstring;

type
  TMsg = packed record
    MsgType, Sender, Receiver, Padding: Cardinal;
    Payload: QWord;
  end;

procedure AppMain; cdecl; public name 'AppMain';
var
  m: TMsg;
begin
  AppApi_Init;
  App_Print(W('rpctest server ready'#10));
  while True do
  begin
    if App_ReceiveIPC(@m) = 1 then
    begin
      if (m.MsgType = $7001) and (m.Payload <> 999) then
        App_Reply(m.Sender, m.Payload * 2 + 1);
    end
    else
      App_WaitIPC;
  end;
end;

end.
