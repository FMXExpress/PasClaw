(*
  PasClaw.Channels.Inbox - what the two-way channels heard, and what PasClaw
  answered, in one place.

  Telegram, Discord, Email, IRC, LINE, Matrix and WhatsApp each run a turn
  on a message and reply, and until now kept nothing: a conversation that
  happened on Telegram could only be found on Telegram. Each of them now
  records the exchange here, after it replies:

    <workspace>/messages/inbox.jsonl
      {"at","channel","chat","from","text","reply"} per line, oldest first

  which the Messages suite app reads (newest first) and the agent can read
  as a file. Bounded: past MaxInboxBytes the oldest lines are dropped, so a
  busy bot cannot fill a disk with its history. Text is cut at
  MaxInboxText per message for the same reason; this is an inbox, not an
  archive.

  Recording never fails a channel: any error here is logged and dropped.
*)
unit PasClaw.Channels.Inbox;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  MaxInboxBytes = 2 * 1024 * 1024;
  MaxInboxText  = 4000;

{ Record one exchange. Channel is the kind ('telegram'); Chat the room,
  chat or address it came in on; From the sender as the channel names
  them; Reply what PasClaw sent back ('' when it sent nothing). }
procedure RecordChannelMessage(const Channel, Chat, From, Text, Reply: string);

{ The newest Limit exchanges, newest first, as a JSON array. }
function InboxJSON(Limit: Integer): string;

{ Where the inbox lives (the active workspace's). }
function InboxPath: string;

implementation

uses
  SyncObjs,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Workspaces;

var
  GInboxLock: TCriticalSection = nil;

function InboxPath: string;
begin
  Result := JoinPath(JoinPath(ActiveWorkspaceRoot, 'messages'), 'inbox.jsonl');
end;

function Cut(const S: string): string;
begin
  if Length(S) <= MaxInboxText then
    Result := S
  else
    Result := Utf8SafeTruncate(S, MaxInboxText) + ' ...';
end;

{ Keep the newest half when the file has grown past the cap: one rewrite
  per few thousand messages, rather than one per message. }
procedure TrimInbox(const Path: string);
var
  L: TStringList;
  Keep: Integer;
begin
  L := TStringList.Create;
  try
    L.LoadFromFile(Path, TEncoding.UTF8);
    Keep := L.Count div 2;
    while L.Count > Keep do
      L.Delete(0);
    L.WriteBOM := False;
    L.SaveToFile(Path, TEncoding.UTF8);
  finally
    L.Free;
  end;
end;

procedure RecordChannelMessage(const Channel, Chat, From, Text, Reply: string);
var
  O: TJsonObject;
  Line, Path: string;
  FS: TFileStream;
  B: TBytes;
begin
  try
    O := TJsonObject.Create;
    try
      O.PutStr('at',      NowIsoUtc);
      O.PutStr('channel', Channel);
      O.PutStr('chat',    Chat);
      O.PutStr('from',    From);
      O.PutStr('text',    Cut(Text));
      O.PutStr('reply',   Cut(Reply));
      Line := O.ToJSON;
    finally
      O.Free;
    end;
    { one record per line, whatever ToJSON's layout }
    Line := StringReplace(StringReplace(Line, #13, '', [rfReplaceAll]),
                          #10, '', [rfReplaceAll]) + #10;
    Path := InboxPath;
    GInboxLock.Acquire;
    try
      EnsureDir(ExtractFileDir(Path));
      if FileExists(Path) then
        FS := TFileStream.Create(Path, fmOpenReadWrite or fmShareDenyWrite)
      else
        FS := TFileStream.Create(Path, fmCreate);
      try
        FS.Seek(0, soEnd);
        B := TEncoding.UTF8.GetBytes(Line);
        if Length(B) > 0 then FS.WriteBuffer(B[0], Length(B));
        if FS.Size > MaxInboxBytes then
        begin
          FreeAndNil(FS);
          TrimInbox(Path);
        end;
      finally
        FS.Free;
      end;
    finally
      GInboxLock.Release;
    end;
  except
    on E: Exception do
      LogWarn('inbox: could not record a %s message: %s', [Channel, E.Message]);
  end;
end;

function InboxJSON(Limit: Integer): string;
var
  L: TStringList;
  Arr: TJsonArray;
  O: TJsonObject;
  I, N: Integer;
  Path: string;
begin
  Arr := TJsonArray.Create;
  try
    Path := InboxPath;
    if FileExists(Path) then
    begin
      L := TStringList.Create;
      try
        GInboxLock.Acquire;
        try
          L.LoadFromFile(Path, TEncoding.UTF8);
        finally
          GInboxLock.Release;
        end;
        N := 0;
        for I := L.Count - 1 downto 0 do
        begin
          if N >= Limit then Break;
          O := JsonTryParse(L[I]);
          if O = nil then Continue;     { a torn last line, say }
          Arr.AddObject(O);
          Inc(N);
        end;
      finally
        L.Free;
      end;
    end;
    Result := Arr.ToJSON;
  finally
    Arr.Free;
  end;
end;

initialization
  GInboxLock := TCriticalSection.Create;

finalization
  FreeAndNil(GInboxLock);

end.
