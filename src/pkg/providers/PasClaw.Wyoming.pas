(*
  PasClaw.Wyoming - a client for the Wyoming protocol (rhasspy/wyoming),
  the one wyoming-piper (text to speech) and wyoming-faster-whisper
  (speech to text) are served over.

  The protocol is events over one TCP connection. An event is

    one line of JSON, ended by a newline:
        {"type": "...", "data": {...}, "data_length": N, "payload_length": M}
    then N bytes of UTF-8 JSON  (more "data", merged over the line's own)
    then M bytes of payload     (raw PCM audio)

  "data", "data_length" and "payload_length" are each optional. Older
  servers put all the data in the line; the current library writes it in
  the data_length block. Both are read here, merged as the library merges
  them (the block's members win). What is sent uses the block, as the
  current library does.

  Three calls, one connection each:

    describe    -> info                                   WyomingDescribe
    synthesize  -> audio-start, audio-chunk..., audio-stop WyomingSynthesize
    transcribe, audio-start, audio-chunk..., audio-stop
                -> transcript                              WyomingTranscribe

  An "error" event from the server ends a call with its text. Events this
  unit has no use for (a streaming server's transcript-chunk, say) are
  skipped. TimeoutMs is wall-clock time for the whole call: connecting,
  sending and waiting for the answer together.

  Every Err is a sentence for a person.
*)
unit PasClaw.Wyoming;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  { where wyoming-piper and wyoming-faster-whisper listen unless told otherwise }
  WyomingDefaultTTSPort = 10200;
  WyomingDefaultSTTPort = 10300;
  { what a call waits when TimeoutMs is 0 or less }
  WyomingDefaultTimeoutMs = 30000;

(* 'host:port', 'tcp://host:port', '[::1]:port' or a bare host (which gets
   DefaultPort) into its parts. False when there is no host, the port is
   not a port, or the address is one of Wyoming's other transports
   (unix://, stdio://), which this client does not speak. *)
function WyomingParseAddress(const Address: string; DefaultPort: Integer;
  out Host: string; out Port: Integer): Boolean;

(* Ask the server what it offers. InfoJson is the info event's data: an
   object with "tts", "asr" and the other services, each a list of programs
   with their voices or models. *)
function WyomingDescribe(const Host: string; Port: Integer; TimeoutMs: Integer;
  out InfoJson, Err: string): Boolean;

(* Text to speech. Voice is a voice name from the server's info, or '' for
   the server's own default. On True a whole WAV file (PCM, in the rate,
   sample width and channel count the server said) has been written to Wav
   at its current position. *)
function WyomingSynthesize(const Host: string; Port: Integer;
  const Text, Voice: string; TimeoutMs: Integer; Wav: TStream;
  out Err: string): Boolean;

(* Speech to text. WavIn is a PCM WAV file, read from the stream's current
   position to its end; the server converts whatever rate and channel count
   it has. Language is a code such as 'en', or '' to leave the choice to
   the server. Text can be '' on True: the server heard no words. *)
function WyomingTranscribe(const Host: string; Port: Integer; WavIn: TStream;
  const Language: string; TimeoutMs: Integer; out Text, Err: string): Boolean;

implementation

uses
  IdGlobal, IdTCPClient, IdIOHandler, IdBuffer,
  PasClaw.JSON;

const
  { the version of the protocol library this was written against; the
    library puts its own in every event it writes }
  ProtocolVersion = '1.12.0';
  { nothing honest is larger; a reply that claims to be is not Wyoming }
  MaxHeaderBytes  = 1024 * 1024;
  MaxDataBytes    = 16 * 1024 * 1024;
  MaxPayloadBytes = 64 * 1024 * 1024;
  MaxAudioBytes   = 512 * 1024 * 1024;
  { audio goes out in pieces of this many sample frames, the library's own
    default }
  FramesPerChunk  = 1024;
  PollMs          = 200;

type
  EWyoming = class(Exception);
  { the connection went away; a reply may still be waiting in the buffer }
  EWyomingClosed = class(EWyoming);

  TWyomingConn = class
  private
    FClient: TIdTCPClient;
    FHost: string;
    FPort: Integer;
    FTimeoutMs: Integer;
    FStart: TIdTicks;
    function Where: string;
    function Remaining: Int64;
    procedure RaiseTimeout;
    procedure RaiseClosed;
    procedure RaiseBadReply;
    procedure Need(Count: Integer);
    function TakeLine: TIdBytes;
  public
    constructor Create(const AHost: string; APort, ATimeoutMs: Integer);
    destructor Destroy; override;
    procedure Connect;
    { Data may be nil; Payload may be empty. }
    procedure Send(const EventType: string; Data: TJsonObject; const Payload: TIdBytes);
    (* The next event. Data is never nil and is the caller's to free. An
       "error" event is raised as EWyoming with the server's text. *)
    procedure Receive(out EventType: string; out Data: TJsonObject; var Payload: TIdBytes);
  end;

function StrToUtf8Bytes(const S: string): TIdBytes;
var
  Raw: RawByteString;
begin
{$IFDEF FPC}
  (* The project's strings hold UTF-8 whatever their codepage tag says
     (see PasClaw.Utils.TagUTF8), and UTF8Encode would re-encode one tagged
     as the system's codepage. Only a string that names some other codepage
     is converted. *)
  if (StringCodePage(S) = CP_UTF8) or (StringCodePage(S) = CP_ACP) or
     (StringCodePage(S) = CP_NONE) then
    Raw := S
  else
    Raw := UTF8Encode(S);
{$ELSE}
  Raw := UTF8Encode(S);
{$ENDIF}
  SetLength(Result, Length(Raw));
  if Length(Raw) > 0 then
    Move(Raw[1], Result[0], Length(Raw));
end;

function Utf8BytesToString(const B: TIdBytes): string;
begin
  if Length(B) = 0 then
  begin
    Result := '';
    Exit;
  end;
{$IFDEF FPC}
  { the project's strings are UTF-8 already: keep the bytes, say what they are }
  SetLength(Result, Length(B));
  Move(B[0], Result[1], Length(B));
  SetCodePage(RawByteString(Result), CP_UTF8, False);
{$ELSE}
  Result := TEncoding.UTF8.GetString(B);
{$ENDIF}
end;

function OneLine(const S: string): string;
begin
  Result := StringReplace(S, #13, '', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '', [rfReplaceAll]);
end;

function HostPort(const Host: string; Port: Integer): string;
begin
  if Pos(':', Host) > 0 then
    Result := '[' + Host + ']:' + IntToStr(Port)
  else
    Result := Host + ':' + IntToStr(Port);
end;

{ ---- TWyomingConn -------------------------------------------------------- }

constructor TWyomingConn.Create(const AHost: string; APort, ATimeoutMs: Integer);
begin
  inherited Create;
  FHost := Trim(AHost);
  FPort := APort;
  if ATimeoutMs <= 0 then
    FTimeoutMs := WyomingDefaultTimeoutMs
  else
    FTimeoutMs := ATimeoutMs;
  FStart := Ticks64;
  FClient := TIdTCPClient.Create(nil);
end;

destructor TWyomingConn.Destroy;
begin
  try
    FClient.Disconnect;
  except
    { it was gone already }
  end;
  FClient.Free;
  inherited Destroy;
end;

function TWyomingConn.Where: string;
begin
  Result := HostPort(FHost, FPort);
end;

function TWyomingConn.Remaining: Int64;
begin
  Result := Int64(FTimeoutMs) - Int64(GetElapsedTicks64(FStart));
end;

procedure TWyomingConn.RaiseTimeout;
var
  Secs: Integer;
begin
  Secs := (FTimeoutMs + 999) div 1000;
  if Secs = 1 then
    raise EWyoming.Create('The Wyoming server at ' + Where + ' did not answer within 1 second.')
  else
    raise EWyoming.Create('The Wyoming server at ' + Where + ' did not answer within ' +
      IntToStr(Secs) + ' seconds.');
end;

procedure TWyomingConn.RaiseClosed;
begin
  raise EWyomingClosed.Create('The Wyoming server at ' + Where +
    ' closed the connection before it answered.');
end;

procedure TWyomingConn.RaiseBadReply;
begin
  raise EWyoming.Create('The server at ' + Where +
    ' sent a reply that is not Wyoming. Check that the address is a Wyoming server''s.');
end;

procedure TWyomingConn.Connect;
begin
  if FHost = '' then
    raise EWyoming.Create('No Wyoming server address is set.');
  if (FPort < 1) or (FPort > 65535) then
    raise EWyoming.Create('The Wyoming server port ' + IntToStr(FPort) + ' is not a port number.');
  try
    FClient.Host := FHost;
    FClient.Port := FPort;
    if Pos(':', FHost) > 0 then
      FClient.IPVersion := Id_IPv6;
    FClient.ConnectTimeout := FTimeoutMs;
    FClient.Connect;
  except
    on E: Exception do
      raise EWyoming.Create('Could not connect to the Wyoming server at ' + Where + '.');
  end;
end;

procedure TWyomingConn.Send(const EventType: string; Data: TJsonObject; const Payload: TIdBytes);
var
  H: TJsonObject;
  DataBytes, LineBytes, Buf: TIdBytes;
  DataJson: string;
  N: Integer;
begin
  if Remaining <= 0 then RaiseTimeout;
  SetLength(DataBytes, 0);
  if Data <> nil then
  begin
    DataJson := Data.ToJSON;
    { the library leaves an empty data object out altogether }
    if StringReplace(OneLine(DataJson), ' ', '', [rfReplaceAll]) <> '{}' then
      DataBytes := StrToUtf8Bytes(DataJson);
  end;
  H := TJsonObject.Create;
  try
    H.PutStr('type', EventType);
    H.PutStr('version', ProtocolVersion);
    if Length(DataBytes) > 0 then H.PutInt('data_length', Length(DataBytes));
    if Length(Payload) > 0 then H.PutInt('payload_length', Length(Payload));
    { one line: a newline inside it would end the header early, and JSON
      has none inside its strings }
    LineBytes := StrToUtf8Bytes(OneLine(H.ToJSON));
  finally
    H.Free;
  end;
  { one write per event, so a server never sees a header without its body }
  SetLength(Buf, Length(LineBytes) + 1 + Length(DataBytes) + Length(Payload));
  N := Length(LineBytes);
  Move(LineBytes[0], Buf[0], N);
  Buf[N] := 10;
  Inc(N);
  if Length(DataBytes) > 0 then
  begin
    Move(DataBytes[0], Buf[N], Length(DataBytes));
    Inc(N, Length(DataBytes));
  end;
  if Length(Payload) > 0 then
    Move(Payload[0], Buf[N], Length(Payload));
  try
    FClient.IOHandler.Write(Buf);
  except
    on E: Exception do RaiseClosed;
  end;
end;

{ Wait until Count bytes of the reply are in hand. }
procedure TWyomingConn.Need(Count: Integer);
var
  IO: TIdIOHandler;
  Left: Int64;
  Before: Integer;
begin
  IO := FClient.IOHandler;
  if IO = nil then RaiseClosed;
  while IO.InputBuffer.Size < Count do
  begin
    Left := Remaining;
    if Left <= 0 then RaiseTimeout;
    if Left > PollMs then Left := PollMs;
    Before := IO.InputBuffer.Size;
    try
      IO.CheckForDataOnSource(Integer(Left));
      if IO.InputBuffer.Size = Before then
        IO.CheckForDisconnect(True, True);
    except
      on E: EWyoming do raise;
      on E: Exception do RaiseClosed;
    end;
  end;
end;

{ The header line, without its newline. }
function TWyomingConn.TakeLine: TIdBytes;
var
  IO: TIdIOHandler;
  P: Integer;
  Nl: TIdBytes;
begin
  IO := FClient.IOHandler;
  if IO = nil then RaiseClosed;
  repeat
    P := IO.InputBuffer.IndexOf(Byte(10));
    if P >= 0 then Break;
    if IO.InputBuffer.Size > MaxHeaderBytes then RaiseBadReply;
    Need(IO.InputBuffer.Size + 1);
  until False;
  SetLength(Result, 0);
  if P > 0 then
    IO.InputBuffer.ExtractToBytes(Result, P, False);
  SetLength(Nl, 0);
  IO.InputBuffer.ExtractToBytes(Nl, 1, False);
  if (Length(Result) > 0) and (Result[Length(Result) - 1] = 13) then
    SetLength(Result, Length(Result) - 1);
end;

procedure TWyomingConn.Receive(out EventType: string; out Data: TJsonObject; var Payload: TIdBytes);
var
  H, Child, Block: TJsonObject;
  Line, Raw: TIdBytes;
  Keys: TStringList;
  DataLen, PayloadLen: Int64;
  I: Integer;
  Msg, Merged: string;
begin
  EventType := '';
  Data := nil;
  SetLength(Payload, 0);
  repeat
    Line := TakeLine;       { a blank line between events is nothing }
  until Length(Line) > 0;
  H := JsonTryParse(Utf8BytesToString(Line));
  if H = nil then RaiseBadReply;
  try
    try
      EventType := H.GetStr('type');
      if EventType = '' then RaiseBadReply;
      DataLen := H.GetInt('data_length', 0);
      PayloadLen := H.GetInt('payload_length', 0);
      if (DataLen < 0) or (DataLen > MaxDataBytes) or
         (PayloadLen < 0) or (PayloadLen > MaxPayloadBytes) then RaiseBadReply;

      Block := nil;
      if DataLen > 0 then
      begin
        Need(Integer(DataLen));
        SetLength(Raw, 0);
        FClient.IOHandler.InputBuffer.ExtractToBytes(Raw, Integer(DataLen), False);
        Block := JsonTryParse(Utf8BytesToString(Raw));
        if Block = nil then RaiseBadReply;
      end;

      (* The line's own data, with the block's members laid over it. Child
         is only a view of H, so what is kept is parsed afresh from text;
         with nothing in the line the block is the data as it stands. *)
      Child := H.ChildObject('data');
      try
        if Child = nil then
        begin
          Data := Block;
          Block := nil;
        end
        else
        begin
          Merged := '';
          Keys := Child.Keys;
          try
            for I := 0 to Keys.Count - 1 do
              if (Block = nil) or not Block.Has(Keys[I]) then
                Merged := Merged + ',"' + JsonEscape(Keys[I]) + '":' + Child.GetRaw(Keys[I], 'null');
          finally
            Keys.Free;
          end;
          if Block <> nil then
          begin
            Keys := Block.Keys;
            try
              for I := 0 to Keys.Count - 1 do
                Merged := Merged + ',"' + JsonEscape(Keys[I]) + '":' + Block.GetRaw(Keys[I], 'null');
            finally
              Keys.Free;
            end;
          end;
          Delete(Merged, 1, 1);
          Data := JsonTryParse('{' + Merged + '}');
          if Data = nil then RaiseBadReply;
        end;
      finally
        Child.Free;
        Block.Free;
      end;
      if Data = nil then Data := TJsonObject.Create;

      if PayloadLen > 0 then
      begin
        Need(Integer(PayloadLen));
        FClient.IOHandler.InputBuffer.ExtractToBytes(Payload, Integer(PayloadLen), False);
      end;

      if EventType = 'error' then
      begin
        Msg := Trim(Data.GetStr('text'));
        if Msg = '' then
          raise EWyoming.Create('The Wyoming server at ' + Where + ' reported an error and did not say what.')
        else
          raise EWyoming.Create('The Wyoming server reported an error: ' + Msg);
      end;
    except
      FreeAndNil(Data);
      raise;
    end;
  finally
    H.Free;
  end;
end;

{ ---- addresses ----------------------------------------------------------- }

function WyomingParseAddress(const Address: string; DefaultPort: Integer;
  out Host: string; out Port: Integer): Boolean;
var
  S, PortStr: string;
  P, I, Colons: Integer;
begin
  Result := False;
  Host := '';
  Port := 0;
  S := Trim(Address);
  if LowerCase(Copy(S, 1, 6)) = 'tcp://' then
    Delete(S, 1, 6)
  else if Pos('://', S) > 0 then
    Exit;                       { unix://, stdio://, http://: not this client's }
  while (S <> '') and (S[Length(S)] = '/') do
    SetLength(S, Length(S) - 1);
  if S = '' then Exit;

  PortStr := '';
  if S[1] = '[' then
  begin
    { [v6-address] or [v6-address]:port }
    P := Pos(']', S);
    if P < 3 then Exit;
    Host := Copy(S, 2, P - 2);
    S := Copy(S, P + 1, MaxInt);
    if S <> '' then
    begin
      if S[1] <> ':' then Exit;
      PortStr := Copy(S, 2, MaxInt);
      if PortStr = '' then Exit;
    end;
  end
  else
  begin
    Colons := 0;
    P := 0;
    for I := 1 to Length(S) do
      if S[I] = ':' then
      begin
        Inc(Colons);
        P := I;
      end;
    if Colons = 1 then
    begin
      Host := Copy(S, 1, P - 1);
      PortStr := Copy(S, P + 1, MaxInt);
      if PortStr = '' then Exit;
    end
    else
      Host := S;                { a name, an IPv4 address or a bare IPv6 one }
  end;

  Host := Trim(Host);
  if (Host = '') or (Pos(' ', Host) > 0) or (Pos('/', Host) > 0) then
  begin
    Host := '';
    Exit;
  end;
  if PortStr = '' then
    Port := DefaultPort
  else
  begin
    for I := 1 to Length(PortStr) do
      if (PortStr[I] < '0') or (PortStr[I] > '9') then
      begin
        Host := '';
        Exit;
      end;
    Port := StrToIntDef(PortStr, 0);
  end;
  if (Port < 1) or (Port > 65535) then
  begin
    Host := '';
    Port := 0;
    Exit;
  end;
  Result := True;
end;

{ ---- WAV ----------------------------------------------------------------- }

procedure PutLE(var B: TIdBytes; Offset: Integer; Value: Cardinal; Count: Integer);
var
  I: Integer;
begin
  for I := 0 to Count - 1 do
  begin
    B[Offset + I] := Byte(Value and $FF);
    Value := Value shr 8;
  end;
end;

function GetLE(const B: TIdBytes; Offset, Count: Integer): Cardinal;
var
  I: Integer;
begin
  Result := 0;
  for I := Count - 1 downto 0 do
    Result := (Result shl 8) or B[Offset + I];
end;

function TagAt(const B: TIdBytes; Offset: Integer; const Tag: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if Offset + 4 > Length(B) then Exit;
  for I := 0 to 3 do
    if B[Offset + I] <> Ord(Tag[I + 1]) then Exit;
  Result := True;
end;

procedure PutTag(var B: TIdBytes; Offset: Integer; const Tag: string);
var
  I: Integer;
begin
  for I := 0 to 3 do
    B[Offset + I] := Byte(Ord(Tag[I + 1]));
end;

{ The 44 bytes in front of DataBytes of PCM. }
function WavHeader(Rate, Width, Channels: Integer; DataBytes: Cardinal): TIdBytes;
begin
  SetLength(Result, 44);
  PutTag(Result, 0, 'RIFF');
  PutLE(Result, 4, 36 + DataBytes, 4);
  PutTag(Result, 8, 'WAVE');
  PutTag(Result, 12, 'fmt ');
  PutLE(Result, 16, 16, 4);
  PutLE(Result, 20, 1, 2);                               { PCM }
  PutLE(Result, 22, Cardinal(Channels), 2);
  PutLE(Result, 24, Cardinal(Rate), 4);
  PutLE(Result, 28, Cardinal(Rate) * Cardinal(Channels) * Cardinal(Width), 4);
  PutLE(Result, 32, Cardinal(Channels * Width), 2);
  PutLE(Result, 34, Cardinal(Width * 8), 2);
  PutTag(Result, 36, 'data');
  PutLE(Result, 40, DataBytes, 4);
end;

(* Find the PCM in a WAV file held in B: where it starts, how long it is
   and its shape. Raises EWyoming, in words for a person, when B is not a
   PCM WAV. *)
procedure ParseWav(const B: TIdBytes; out Rate, Width, Channels, DataAt, DataLen: Integer);
var
  P, Format, Bits, Align: Integer;
  Size: Cardinal;
  HaveFmt: Boolean;
begin
  Rate := 0; Width := 0; Channels := 0; DataAt := 0; DataLen := 0;
  if (Length(B) < 12) or not TagAt(B, 0, 'RIFF') or not TagAt(B, 8, 'WAVE') then
    raise EWyoming.Create('The audio is not a WAV file, which is what a Wyoming server is sent.');
  HaveFmt := False;
  P := 12;
  while P + 8 <= Length(B) do
  begin
    Size := GetLE(B, P + 4, 4);
    if TagAt(B, P, 'fmt ') then
    begin
      if (Size < 16) or (P + 8 + 16 > Length(B)) then
        raise EWyoming.Create('The WAV file is damaged: its format block is cut short.');
      Format := Integer(GetLE(B, P + 8, 2));
      Channels := Integer(GetLE(B, P + 10, 2));
      Rate := Integer(GetLE(B, P + 12, 4));
      Bits := Integer(GetLE(B, P + 22, 2));
      { WAVE_FORMAT_EXTENSIBLE keeps the real format in its sub-format }
      if (Format = $FFFE) and (Size >= 26) and (P + 8 + 26 <= Length(B)) then
        Format := Integer(GetLE(B, P + 8 + 24, 2));
      if Format <> 1 then
        raise EWyoming.Create('The WAV file is not plain PCM audio (it is compressed or floating point), ' +
          'which is what a Wyoming server is sent.');
      if (Bits < 8) or (Bits > 32) or (Bits mod 8 <> 0) or (Channels < 1) or (Rate < 1) then
        raise EWyoming.Create('The WAV file has a sample format a Wyoming server cannot be sent.');
      Width := Bits div 8;
      HaveFmt := True;
    end
    else if TagAt(B, P, 'data') then
    begin
      if not HaveFmt then
        raise EWyoming.Create('The WAV file is damaged: the audio comes before its format.');
      DataAt := P + 8;
      { a recorder that was cut off, or one that streamed, leaves a size
        that is zero or runs past the end: take what is there }
      if (Size = 0) or (Size > Cardinal(Length(B) - DataAt)) then
        DataLen := Length(B) - DataAt
      else
        DataLen := Integer(Size);
      Align := Width * Channels;
      DataLen := DataLen - (DataLen mod Align);
      if DataLen <= 0 then
        raise EWyoming.Create('The WAV file has no audio in it.');
      Exit;
    end;
    if Size > Cardinal(Length(B) - P - 8) then Break;
    P := P + 8 + Integer(Size) + Integer(Size and 1);      { chunks are padded to even }
  end;
  if HaveFmt then
    raise EWyoming.Create('The WAV file has no audio in it.')
  else
    raise EWyoming.Create('The WAV file is damaged: it has no format block.');
end;

{ ---- the three calls ----------------------------------------------------- }

function Unexpected(const Host: string; Port: Integer; E: Exception): string;
begin
  if E is EWyoming then
    Result := E.Message
  else
    Result := 'The request to the Wyoming server at ' + HostPort(Trim(Host), Port) +
      ' failed: ' + E.Message;
end;

function WyomingDescribe(const Host: string; Port: Integer; TimeoutMs: Integer;
  out InfoJson, Err: string): Boolean;
var
  C: TWyomingConn;
  EventType: string;
  Data: TJsonObject;
  Payload, None: TIdBytes;
begin
  Result := False;
  InfoJson := '';
  Err := '';
  SetLength(None, 0);
  try
    C := TWyomingConn.Create(Host, Port, TimeoutMs);
    try
      C.Connect;
      C.Send('describe', nil, None);
      repeat
        C.Receive(EventType, Data, Payload);
        try
          if EventType = 'info' then
          begin
            InfoJson := Data.ToJSON;
            Result := True;
          end;
        finally
          Data.Free;
        end;
      until Result;
    finally
      C.Free;
    end;
  except
    on E: Exception do
    begin
      Result := False;
      InfoJson := '';
      Err := Unexpected(Host, Port, E);
    end;
  end;
end;

function WyomingSynthesize(const Host: string; Port: Integer;
  const Text, Voice: string; TimeoutMs: Integer; Wav: TStream;
  out Err: string): Boolean;
var
  C: TWyomingConn;
  EventType: string;
  Req, VoiceObj, Data: TJsonObject;
  Payload, None, Header: TIdBytes;
  Pcm: TMemoryStream;
  Rate, Width, Channels: Integer;
  Done: Boolean;
begin
  Result := False;
  Err := '';
  SetLength(None, 0);
  Rate := 0; Width := 0; Channels := 0;
  try
    if Wav = nil then
      raise EWyoming.Create('There is nowhere to put the audio.');
    if Trim(Text) = '' then
      raise EWyoming.Create('There is no text to speak.');
    Pcm := TMemoryStream.Create;
    C := TWyomingConn.Create(Host, Port, TimeoutMs);
    try
      C.Connect;
      Req := TJsonObject.Create;
      try
        Req.PutStr('text', Text);
        if Trim(Voice) <> '' then
        begin
          VoiceObj := TJsonObject.Create;
          VoiceObj.PutStr('name', Trim(Voice));
          Req.PutObject('voice', VoiceObj);
        end;
        C.Send('synthesize', Req, None);
      finally
        Req.Free;
      end;

      Done := False;
      repeat
        C.Receive(EventType, Data, Payload);
        try
          if (EventType = 'audio-start') or (EventType = 'audio-chunk') then
          begin
            { the format is in both; a server that skips audio-start still
              says it with each chunk }
            if Rate = 0 then
            begin
              Rate := Integer(Data.GetInt('rate', 0));
              Width := Integer(Data.GetInt('width', 0));
              Channels := Integer(Data.GetInt('channels', 0));
              if (Rate < 1) or (Width < 1) or (Width > 4) or (Channels < 1) or (Channels > 64) then
                raise EWyoming.Create('The Wyoming server at ' + HostPort(Trim(Host), Port) +
                  ' sent audio without saying what format it is in.');
            end;
            if (EventType = 'audio-chunk') and (Length(Payload) > 0) then
            begin
              if Pcm.Size + Length(Payload) > MaxAudioBytes then
                raise EWyoming.Create('The Wyoming server sent more audio than can be kept.');
              Pcm.WriteBuffer(Payload[0], Length(Payload));
            end;
          end
          else if EventType = 'audio-stop' then
            Done := True;
        finally
          Data.Free;
        end;
      until Done;

      if Pcm.Size = 0 then
        raise EWyoming.Create('The Wyoming server at ' + HostPort(Trim(Host), Port) +
          ' answered with no audio.');
      Header := WavHeader(Rate, Width, Channels, Cardinal(Pcm.Size));
      Wav.WriteBuffer(Header[0], Length(Header));
      Wav.WriteBuffer(Pcm.Memory^, Pcm.Size);
      Result := True;
    finally
      C.Free;
      Pcm.Free;
    end;
  except
    on E: Exception do
    begin
      Result := False;
      Err := Unexpected(Host, Port, E);
    end;
  end;
end;

function AudioData(Rate, Width, Channels: Integer; TimestampMs: Int64): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutInt('rate', Rate);
  Result.PutInt('width', Width);
  Result.PutInt('channels', Channels);
  Result.PutInt('timestamp', TimestampMs);
end;

function WyomingTranscribe(const Host: string; Port: Integer; WavIn: TStream;
  const Language: string; TimeoutMs: Integer; out Text, Err: string): Boolean;
var
  C: TWyomingConn;
  EventType: string;
  Req, Data: TJsonObject;
  Payload, None, Audio, Piece: TIdBytes;
  Rate, Width, Channels, DataAt, DataLen: Integer;
  Count: Int64;
  Sent, N, ChunkBytes: Integer;
  Frames: Int64;
begin
  Result := False;
  Text := '';
  Err := '';
  SetLength(None, 0);
  try
    if WavIn = nil then
      raise EWyoming.Create('There is no audio to transcribe.');
    Count := WavIn.Size - WavIn.Position;
    if Count <= 0 then
      raise EWyoming.Create('There is no audio to transcribe.');
    if Count > MaxAudioBytes then
      raise EWyoming.Create('The audio is too long to send to a Wyoming server in one piece.');
    SetLength(Audio, Integer(Count));
    WavIn.ReadBuffer(Audio[0], Integer(Count));
    ParseWav(Audio, Rate, Width, Channels, DataAt, DataLen);

    C := TWyomingConn.Create(Host, Port, TimeoutMs);
    try
      C.Connect;
      try
        Req := TJsonObject.Create;
        try
          if Trim(Language) <> '' then
            Req.PutStr('language', Trim(Language));
          C.Send('transcribe', Req, None);
        finally
          Req.Free;
        end;

        Req := AudioData(Rate, Width, Channels, 0);
        try
          C.Send('audio-start', Req, None);
        finally
          Req.Free;
        end;

        ChunkBytes := FramesPerChunk * Width * Channels;
        Sent := 0;
        while Sent < DataLen do
        begin
          N := DataLen - Sent;
          if N > ChunkBytes then N := ChunkBytes;
          SetLength(Piece, N);
          Move(Audio[DataAt + Sent], Piece[0], N);
          Frames := Sent div (Width * Channels);
          Req := AudioData(Rate, Width, Channels, (Frames * 1000) div Rate);
          try
            C.Send('audio-chunk', Req, Piece);
          finally
            Req.Free;
          end;
          Inc(Sent, N);
        end;

        Frames := DataLen div (Width * Channels);
        Req := TJsonObject.Create;
        try
          Req.PutInt('timestamp', (Frames * 1000) div Rate);
          C.Send('audio-stop', Req, None);
        finally
          Req.Free;
        end;
      except
        { a server that gives up part-way says why and hangs up: go and
          read what it said rather than report the hang-up }
        on E: EWyomingClosed do ;
      end;

      repeat
        C.Receive(EventType, Data, Payload);
        try
          if EventType = 'transcript' then
          begin
            Text := Trim(Data.GetStr('text'));
            Result := True;
          end;
        finally
          Data.Free;
        end;
      until Result;
    finally
      C.Free;
    end;
  except
    on E: Exception do
    begin
      Result := False;
      Text := '';
      Err := Unexpected(Host, Port, E);
    end;
  end;
end;

end.
