{
  =========================================================================
  NekkoOS - A 64-bit x86-64 Educational Operating System
  Copyright (C) 2026 Nguyen Duy Thanh (Nekkochan)
  Licensed under the GNU General Public License v3.0 (GPLv3)
  =========================================================================
  MODULE: auth_app - the authority server (replaces the kernel's sudo).

  Runs in Ring 3 and is the only thread started with CAP_AUTHORITY. A client
  that wants to act as root asks it:
    AUTH_OPEN   (call)  -> reply: the client's address of a private one-page
                           buffer shared with this server (0 on failure).
    AUTH_VERIFY (call)  -> the client has written its password (UTF-16, NUL
                           ended) into that buffer. Reply: 1 elevated,
                           0 wrong password, 2 not in SUDOERS, 3 error.
  The account is whoever the KERNEL says the caller is (App_GetThreadUID),
  never a name the client supplies. On success the server asks the kernel
  to raise that thread to root (syscall 112); the client gives it back with
  syscall 113 when its command is done.
  =========================================================================
}
unit auth_app;

{$mode objfpc}
{$TYPEINFO OFF}
{$M-}

interface

procedure AppMain; cdecl;

implementation

uses app_api, fs_client, libc, kstring, kerncrypto;

const
  OFF_REQ_NAME    = 4096;
  OFF_RESP_DATA   = 8192;

  IPC_READ_REQ     = 30;
  IPC_READ_SIZE    = 31;
  IPC_READ_ACK     = 311;
  IPC_READ_CHUNK   = 38;
  IPC_READ_CHUNK_OK = 39;
  IPC_READ_EOF     = 42;
  READ_ATTEMPTS    = 3;
  IPC_CD_REQ       = 36;
  IPC_CD_REPLY     = 37;

  AUTH_OPEN   = $A001;
  AUTH_VERIFY = $A002;

  SLOTS = 16;

var
  FAT16_PID: Cardinal = 0;
  SharedMem: Pointer = nil;
  Msg: array[0..2] of QWord;

  SlotClient: array[0..SLOTS - 1] of Integer;
  SlotSerial: array[0..SLOTS - 1] of QWord;   { process the slot was made for }
  SlotMine: array[0..SLOTS - 1] of QWord;     { address in this process }
  SlotTheirs: array[0..SLOTS - 1] of QWord;   { address in the client }
  NextSlot: Integer = 0;

  PassFileBuf: array[0..4095] of Byte;
  SudoersBuf: array[0..1023] of Byte;

  LineUser: array[0..31] of Word;
  LineSalt: array[0..64] of Word;
  LineHash: array[0..64] of Word;
  LineUID: array[0..15] of Word;
  Pass: array[0..63] of Word;
  SaltBytes: array[0..31] of Byte;
  HashInputBuf: array[0..127] of Byte;
  ComputedHash: array[0..31] of Byte;
  ComputedHashHex: array[0..79] of Word;

function SharedNameBuffer: PWord; inline;
begin
  SharedNameBuffer := PWord(PByte(SharedMem) + OFF_REQ_NAME);
end;

function SharedRespData: PByte; inline;
begin
  SharedRespData := PByte(PByte(SharedMem) + OFF_RESP_DATA);
end;

procedure StringToSharedBuffer(source: PWord; dest: PWord); inline;
begin
  StrCpyLimited(dest, source, 4096);
end;

function ReadFileIPC(fileName: PWord; fileBuffer: PByte; bufferCapacity: Cardinal): Cardinal;
var
  attempt: Integer;
  fileSize, offset, nextOffset: Cardinal;
  dataChunk: PByte;
  i: Integer;
  gap, tooBig: Boolean;
begin
  ReadFileIPC := 0;

  { Wipe the destination before the first attempt. This buffer is static and
    outlives a failed attempt, so without this any byte a short transfer
    leaves untouched still holds the previous login's text, and the caller
    goes on to hash it as if it were fresh file content. That is what made
    /ETC/PASSWD read correctly but verify wrongly, intermittently. }
  if bufferCapacity > 0 then
    for i := 0 to Integer(bufferCapacity) - 1 do
      fileBuffer[i] := 0;

  for attempt := 1 to READ_ATTEMPTS do
  begin
    StringToSharedBuffer(fileName, SharedNameBuffer);
    App_SendIPC(FAT16_PID, IPC_READ_REQ, 0);

    fileSize   := 0;
    nextOffset := 0;
    gap        := False;
    tooBig     := False;
    dataChunk  := SharedRespData;

    while True do
    begin
      if App_ReceiveIPC(@Msg[0]) = 1 then
      begin
        if App_MsgSender(@Msg[0]) = FAT16_PID then
        begin
          if App_MsgType(@Msg[0]) = IPC_READ_SIZE then
          begin
            fileSize := Cardinal(App_MsgPayload(@Msg[0]));
            if fileSize = 0 then Break;
            { A PASSWD file larger than the real buffer must be refused, not
              truncated into - refusing is what keeps a bloated account
              database from overwriting this process's memory. }
            if fileSize > bufferCapacity then
            begin
              App_Print(W(#10'[!!!] FATAL: File too large for buffer (potential overflow blocked)!'#10));
              App_SendIPC(FAT16_PID, IPC_READ_ACK, 0);
              tooBig := True;
              Break;
            end;
            App_SendIPC(FAT16_PID, IPC_READ_ACK, 0);
          end
          else if App_MsgType(@Msg[0]) = IPC_READ_CHUNK then
          begin
            offset := Cardinal(App_MsgPayload(@Msg[0]));
            { The daemon only sends the next sector once this one is acked,
              so the offsets must arrive back to back. Anything else means a
              chunk went missing, and copying it at its own offset would
              leave a hole that the buffer quietly fills with old data. }
            if offset <> nextOffset then
            begin
              gap := True;
              if offset < nextOffset then
                App_SendIPC(FAT16_PID, IPC_READ_CHUNK_OK, 0);
            end
            else
            begin
              i := 0;
              while i < 512 do
              begin
                if (Cardinal(i) + nextOffset < fileSize) and
                   (Cardinal(i) + nextOffset < bufferCapacity) then
                  fileBuffer[nextOffset + i] := dataChunk[i];
                Inc(i);
              end;
              nextOffset := nextOffset + 512;
              App_SendIPC(FAT16_PID, IPC_READ_CHUNK_OK, 0);
            end;
          end
          else if App_MsgType(@Msg[0]) = IPC_READ_EOF then
            Break;
        end;
        { Junk letter: drop it and keep waiting. Falling through to WaitIPC here
          would sleep on a mailbox that already has a message in it. }
        Continue;
      end;
      App_WaitIPC;
    end;

    { Do not take the daemon's word for it. EOF only means the daemon stopped
      sending; it does not prove every byte arrived, and a short or gapped
      transfer has to be reported as a failure instead of being handed back
      as a complete file. }
    if (fileSize <> 0) and (not gap) and (nextOffset >= fileSize) then
    begin
      ReadFileIPC := fileSize;
      Exit;
    end;

    if tooBig then Exit;
  end;

  ReadFileIPC := 0;
end;

{ Change the daemon's working directory. Returns the daemon's verdict. }
function ChangeDirectoryIPC(dirName: PWord): Boolean;
begin
  StringToSharedBuffer(dirName, SharedNameBuffer);
  App_SendIPC(FAT16_PID, IPC_CD_REQ, 0);
  while True do
  begin
    if App_ReceiveIPC(@Msg[0]) = 1 then
    begin
      if App_MsgSender(@Msg[0]) = FAT16_PID then
      begin
        if App_MsgType(@Msg[0]) = IPC_CD_REPLY then
        begin
          ChangeDirectoryIPC := App_MsgPayload(@Msg[0]) = 1;
          Exit;
        end;
      end;
      Continue;
    end;
    App_WaitIPC;
  end;
end;


{ Find the PASSWD line of account `uid`, check `Pass` against it. Leaves the
  user name in LineUser. 1 ok, 0 wrong password / unknown account, 3 error. }
function CheckPassword(uid: Cardinal): Integer;
var
  passSize: Cardinal;
  i, u, s, h, n, stage, saltLen, passLen, len, k: Integer;
  c: Word;
begin
  CheckPassword := 3;
  if not ChangeDirectoryIPC(W('ETC')) then Exit;
  passSize := ReadFileIPC(W('PASSWD'), @PassFileBuf[0], 4096);
  ChangeDirectoryIPC(W('\'));
  if passSize = 0 then Exit;

  CheckPassword := 0;
  i := 0;
  while i < Integer(passSize) do
  begin
    u := 0; s := 0; h := 0; n := 0; stage := 0;
    while (i < Integer(passSize)) and (PassFileBuf[i] <> 10) and (PassFileBuf[i] <> 13) do
    begin
      c := Word(PassFileBuf[i]);
      if c = Ord(':') then Inc(stage)
      else if (stage = 0) and (u < 31) then begin LineUser[u] := c; Inc(u); end
      else if (stage = 1) and (s < 64) then begin LineSalt[s] := c; Inc(s); end
      else if (stage = 2) and (h < 64) then begin LineHash[h] := c; Inc(h); end
      else if (stage = 3) and (n < 15) then begin LineUID[n] := c; Inc(n); end;
      Inc(i);
    end;
    LineUser[u] := 0; LineSalt[s] := 0; LineHash[h] := 0; LineUID[n] := 0;

    if (u > 0) and (Atoi(@LineUID[0]) = uid) then
    begin
      saltLen := HexToBytes(@LineSalt[0], @SaltBytes[0], 32);
      passLen := 0;
      while (passLen < 63) and (Pass[passLen] <> 0) do Inc(passLen);
      len := 0;
      for k := 0 to saltLen - 1 do begin HashInputBuf[len] := SaltBytes[k]; Inc(len); end;
      for k := 0 to passLen - 1 do begin HashInputBuf[len] := Byte(Pass[k]); Inc(len); end;
      SHA256_Compute(@HashInputBuf[0], QWord(len), @ComputedHash[0]);
      BytesToHex(@ComputedHash[0], 32, @ComputedHashHex[0]);
      if ConstantTimeEq(@ComputedHashHex[0], @LineHash[0], 64) <> 0 then
        CheckPassword := 1
      else
        CheckPassword := 0;
      Break;
    end;
    while (i < Integer(passSize)) and ((PassFileBuf[i] = 10) or (PassFileBuf[i] = 13)) do
      Inc(i);
  end;
end;

{ Is the account in LineUser listed in /ETC/SUDOERS (one name per line)? }
function InSudoers: Boolean;
var
  size: Cardinal;
  i, j, k: Integer;
  same: Boolean;
begin
  InSudoers := False;
  if not ChangeDirectoryIPC(W('ETC')) then Exit;
  size := ReadFileIPC(W('SUDOERS'), @SudoersBuf[0], 1024);
  ChangeDirectoryIPC(W('\'));
  if size = 0 then Exit;
  i := 0;
  while i < Integer(size) do
  begin
    j := i;
    while (j < Integer(size)) and (SudoersBuf[j] <> 10) and (SudoersBuf[j] <> 13) do Inc(j);
    { line = [i, j) }
    same := True;
    k := 0;
    while (j - i > k) or (LineUser[k] <> 0) do
    begin
      if (j - i <= k) or (LineUser[k] = 0) or (Word(SudoersBuf[i + k]) <> LineUser[k]) then
      begin
        same := False;
        Break;
      end;
      Inc(k);
    end;
    if same and (k > 0) then
    begin
      InSudoers := True;
      Exit;
    end;
    i := j;
    while (i < Integer(size)) and ((SudoersBuf[i] = 10) or (SudoersBuf[i] = 13)) do Inc(i);
  end;
end;

procedure FreeSlot(s: Integer);
begin
  App_FreeMem(SlotMine[s], 1);
  SlotClient[s] := -1;
end;

{ Slot of the live process behind thread `client`. A slot left by an earlier
  process that had the same thread id is released, never reused: the new
  process has no such buffer mapped. }
function FindSlot(client: Integer): Integer;
var i: Integer;
begin
  FindSlot := -1;
  for i := 0 to SLOTS - 1 do
    if SlotClient[i] = client then
    begin
      if SlotSerial[i] = App_ThreadSerial(Cardinal(client)) then FindSlot := i
      else FreeSlot(i);
      Exit;
    end;
end;

procedure DoOpen(client: Cardinal);
var
  s: Integer;
  mine, theirs: QWord;
begin
  s := FindSlot(Integer(client));
  if s >= 0 then
  begin
    App_Reply(client, SlotTheirs[s]);
    Exit;
  end;
  mine := App_CreateSharedBuffer(client, 1, theirs);
  if mine = 0 then
  begin
    App_Reply(client, 0);
    Exit;
  end;
  { Round-robin; the slot being taken may still belong to someone. }
  s := NextSlot;
  NextSlot := (NextSlot + 1) mod SLOTS;
  if SlotClient[s] >= 0 then FreeSlot(s);
  SlotClient[s] := Integer(client);
  SlotSerial[s] := App_ThreadSerial(client);
  SlotMine[s] := mine;
  SlotTheirs[s] := theirs;
  App_Reply(client, theirs);
end;

procedure DoVerify(client: Cardinal);
var
  s, r, k: Integer;
  uid: Cardinal;
  src: PWord;
begin
  s := FindSlot(Integer(client));
  if s < 0 then begin App_Reply(client, 3); Exit; end;
  src := PWord(SlotMine[s]);
  for k := 0 to 62 do Pass[k] := src[k];
  Pass[63] := 0;
  { The password does not stay in the shared page. }
  for k := 0 to 63 do src[k] := 0;

  uid := App_GetThreadUID(client);
  r := CheckPassword(uid);
  if r = 1 then
  begin
    if not InSudoers then r := 2
    else if App_Elevate(client) = 0 then r := 3
    else r := 1;
  end;
  ZeroMemChar(@Pass[0], 64);
  ZeroMemChar(@LineHash[0], 65);
  ZeroMemChar(@LineSalt[0], 65);
  ZeroMemByte(@SaltBytes[0], 32);
  ZeroMemByte(@HashInputBuf[0], 128);
  ZeroMemByte(@ComputedHash[0], 32);
  ZeroMemChar(@ComputedHashHex[0], 80);
  App_Reply(client, QWord(r));
end;

procedure AppMain; cdecl; public name 'AppMain';
var
  pid, i: LongInt;
begin
  AppApi_Init;
  for i := 0 to SLOTS - 1 do SlotClient[i] := -1;
  SharedMem := Fs_Window;
  pid := App_GetPIDByName(W('FAT16.EXE'));
  if pid = -1 then
  begin
    App_Print(W('[!] auth: FAT16.EXE not found'#10));
    App_Exit;
    while True do App_WaitIPC;
  end;
  FAT16_PID := Cardinal(pid);
  App_Print(W('auth server ready'#10));

  while True do
  begin
    if App_ReceiveIPC(@Msg[0]) = 1 then
    begin
      if App_MsgType(@Msg[0]) = $DEAD then App_Exit
      else if App_MsgType(@Msg[0]) = AUTH_OPEN then DoOpen(App_MsgSender(@Msg[0]))
      else if App_MsgType(@Msg[0]) = AUTH_VERIFY then DoVerify(App_MsgSender(@Msg[0]));
    end
    else
      App_WaitIPC;
  end;
end;

end.
