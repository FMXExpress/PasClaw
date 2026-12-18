program wyoming_tests;
(*
  Pins PasClaw.Wyoming against a fake Wyoming server run in this process
  on a loopback port the system picks: describe, synthesize (the WAV that
  comes back), transcribe (the events and the PCM the server was sent),
  both ways a server can write an event's data (in the header line, and in
  the data_length block after it), and what a person is told when the
  server reports an error, is not there, hangs up, or never answers.

  The fake reads and writes the wire format with its own code, not the
  unit's, so a mistake in the unit's framing cannot cancel itself out.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  IdTCPServer, IdContext, IdIOHandler, IdGlobal,
  PasClaw.JSON, PasClaw.Wyoming;

type
  { how the fake writes an event's data }
  TStyle = (stBlock,    { in the data_length block, as the current library does }
            stInline,   { in the header line, as older servers do }
            stMixed);   { both: stale values in the line, the real ones in the block }
  TBehaviour = (bhNormal, bhError, bhSilent, bhHangUp, bhNoAudioStart, bhGarbage);

  TFake = class
  public
    Server: TIdTCPServer;
    Lock: TCriticalSection;
    Style: TStyle;
    Behaviour: TBehaviour;
    Rate, Width, Channels: Integer;      { what synthesize answers in }
    { what the last connection sent }
    Events: string;                      { the event types, comma separated }
    SynthText, SynthVoice: string;
    HasVoice: Boolean;
    Language: string;
    HasLanguage: Boolean;
    StartRate, StartWidth, StartChannels: Integer;
    ChunkFormatsOk: Boolean;
    ChunkCount, MaxChunk: Integer;
    StopTimestamp: Int64;
    Pcm: TMemoryStream;
    Versions: Integer;                   { events that carried "version" }
    constructor Create;
    destructor Destroy; override;
    procedure Reset;
    function Port: Integer;
    procedure Execute(AContext: TIdContext);
    procedure SendEv(IO: TIdIOHandler; const EvType, DataJson: string; const Payload: TIdBytes);
  end;

var
  Failures: Integer = 0;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Failures);
  end;
end;

procedure ExpectEq(const Got, Want, Msg: string);
begin
  ExpectTrue(Got = Want, Msg + ': got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectInt(Got, Want: Int64; const Msg: string);
begin
  ExpectTrue(Got = Want, Msg + ': got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

function Has(const Hay, Needle: string): Boolean;
begin
  Result := Pos(Needle, Hay) > 0;
end;

function RawBytes(const S: string): TIdBytes;
var
  R: RawByteString;
begin
{$IFDEF FPC}
  R := S;                      { the bytes as they are: they are UTF-8 }
{$ELSE}
  R := UTF8Encode(S);
{$ENDIF}
  SetLength(Result, Length(R));
  if Length(R) > 0 then Move(R[1], Result[0], Length(R));
end;

function RawString(const B: TIdBytes): string;
begin
  Result := '';
  if Length(B) = 0 then Exit;
{$IFDEF FPC}
  (* Left with the tag every literal here has, so that joining the two
     never sets off a conversion between codepages. *)
  SetLength(Result, Length(B));
  Move(B[0], Result[1], Length(B));
{$ELSE}
  Result := TEncoding.UTF8.GetString(B);
{$ENDIF}
end;

(* The same text. Under FPC that is the same bytes: a codepage tag is not
   allowed a say, as "=" would give it. *)
function SameText8(const A, B: string): Boolean;
begin
{$IFDEF FPC}
  Result := (Length(A) = Length(B)) and ((Length(A) = 0) or CompareMem(@A[1], @B[1], Length(A)));
{$ELSE}
  Result := A = B;
{$ENDIF}
end;

function HexOf(const S: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
    Result := Result + IntToHex(Ord(S[I]), 2);
end;

{ 'e' with an acute accent, as the project's strings hold it }
function EAcute: string;
var
  B: TIdBytes;
begin
  SetLength(B, 2);
  B[0] := $C3; B[1] := $A9;
  Result := RawString(B);
end;

{ Deterministic bytes, different for each Seed. }
function Pattern(Count, Seed: Integer): TIdBytes;
var
  I: Integer;
begin
  SetLength(Result, Count);
  for I := 0 to Count - 1 do
    Result[I] := Byte((I * 7 + Seed * 31 + (I div 251)) and $FF);
end;

procedure Append(var A: TIdBytes; const B: TIdBytes);
var
  N: Integer;
begin
  N := Length(A);
  SetLength(A, N + Length(B));
  if Length(B) > 0 then Move(B[0], A[N], Length(B));
end;

{ ---- the fake server ----------------------------------------------------- }

constructor TFake.Create;
begin
  inherited Create;
  Lock := TCriticalSection.Create;
  Pcm := TMemoryStream.Create;
  Rate := 22050; Width := 2; Channels := 1;
  Server := TIdTCPServer.Create(nil);
  Server.DefaultPort := 0;
  with Server.Bindings.Add do
  begin
    IP := '127.0.0.1';
    Port := 0;                 { the system picks a free one }
  end;
  Server.OnExecute := Execute;
  Server.Active := True;
end;

destructor TFake.Destroy;
begin
  Server.Active := False;
  Server.Free;
  Pcm.Free;
  Lock.Free;
  inherited Destroy;
end;

function TFake.Port: Integer;
begin
  Result := Server.Bindings[0].Port;
end;

procedure TFake.Reset;
begin
  Lock.Enter;
  try
    Events := '';
    SynthText := ''; SynthVoice := ''; HasVoice := False;
    Language := ''; HasLanguage := False;
    StartRate := 0; StartWidth := 0; StartChannels := 0;
    ChunkFormatsOk := True;
    ChunkCount := 0; MaxChunk := 0;
    StopTimestamp := -1;
    Versions := 0;
    Pcm.Clear;
  finally
    Lock.Leave;
  end;
end;

procedure TFake.SendEv(IO: TIdIOHandler; const EvType, DataJson: string; const Payload: TIdBytes);
var
  Line: string;
  Data, Buf: TIdBytes;
begin
  SetLength(Data, 0);
  Line := '{"type":"' + EvType + '"';
  if DataJson <> '' then
    case Style of
      stInline:
        Line := Line + ',"data":' + DataJson;
      stBlock:
        begin
          Data := RawBytes(DataJson);
          Line := Line + ',"data_length":' + IntToStr(Length(Data));
        end;
      stMixed:
        begin
          Data := RawBytes(DataJson);
          Line := Line + ',"data":{"width":9,"text":"stale","inline_only":7,"inline_note":"caf\u00e9"}' +
            ',"data_length":' + IntToStr(Length(Data));
        end;
    end;
  if Length(Payload) > 0 then
    Line := Line + ',"payload_length":' + IntToStr(Length(Payload));
  Line := Line + '}'#10;
  Buf := RawBytes(Line);
  Append(Buf, Data);
  Append(Buf, Payload);
  IO.Write(Buf);
end;

{ Called again and again for a connection: one event each time. }
procedure TFake.Execute(AContext: TIdContext);
var
  IO: TIdIOHandler;
  Line, EvType, AudioJson: string;
  H, D, Child: TJsonObject;
  Raw, Payload, None: TIdBytes;
  N: Integer;
begin
  IO := AContext.Connection.IOHandler;
  SetLength(None, 0);
  Line := IO.ReadLn;                       { the header is plain ASCII }
  if Line = '' then Exit;
  H := TJsonObject.Parse(Line);
  D := nil;
  try
    EvType := H.GetStr('type');
    (* The data is in the block or in the line; a client has no reason to
       split it over both. Never merged member by member with PutRaw, which
       does not keep an accent whole. *)
    N := H.GetInt('data_length', 0);
    Child := H.ChildObject('data');
    if N > 0 then
    begin
      SetLength(Raw, 0);
      IO.ReadBytes(Raw, N, False);
      D := TJsonObject.Parse(RawString(Raw));
    end
    else if Child <> nil then
      D := TJsonObject.Parse(Child.ToJSON)
    else
      D := TJsonObject.Create;
    Child.Free;
    SetLength(Payload, 0);
    N := H.GetInt('payload_length', 0);
    if N > 0 then IO.ReadBytes(Payload, N, False);

    Lock.Enter;
    try
      if Events <> '' then Events := Events + ',';
      Events := Events + EvType;
      if H.Has('version') then Inc(Versions);
      if EvType = 'synthesize' then
      begin
        SynthText := D.GetStr('text');
        Child := D.ChildObject('voice');
        HasVoice := Child <> nil;
        if Child <> nil then
        begin
          SynthVoice := Child.GetStr('name');
          Child.Free;
        end;
      end
      else if EvType = 'transcribe' then
      begin
        HasLanguage := D.Has('language');
        Language := D.GetStr('language');
      end
      else if EvType = 'audio-start' then
      begin
        StartRate := D.GetInt('rate');
        StartWidth := D.GetInt('width');
        StartChannels := D.GetInt('channels');
      end
      else if EvType = 'audio-chunk' then
      begin
        Inc(ChunkCount);
        if Length(Payload) > MaxChunk then MaxChunk := Length(Payload);
        if (D.GetInt('rate') <> StartRate) or (D.GetInt('width') <> StartWidth) or
           (D.GetInt('channels') <> StartChannels) then
          ChunkFormatsOk := False;
        if Length(Payload) > 0 then Pcm.WriteBuffer(Payload[0], Length(Payload));
      end
      else if EvType = 'audio-stop' then
        StopTimestamp := D.GetInt('timestamp', -1);
    finally
      Lock.Leave;
    end;

    case Behaviour of
      bhSilent:
        Exit;                              { take it all in, say nothing }
      bhHangUp:
        begin
          AContext.Connection.Disconnect;
          Exit;
        end;
      bhGarbage:
        begin
          IO.Write(RawBytes('HTTP/1.1 400 Bad Request'#13#10#13#10));
          Exit;
        end;
      bhError:
        begin
          if (EvType = 'describe') or (EvType = 'synthesize') or (EvType = 'audio-stop') then
            SendEv(IO, 'error', '{"text":"voice not found: nobody","code":"missing"}', None);
          Exit;
        end;
    end;

    if EvType = 'describe' then
    begin
      { something this client has no use for, payload and all, comes first }
      SendEv(IO, 'x-noise', '{"n":1}', Pattern(300, 9));
      SendEv(IO, 'info', '{"asr":[{"name":"fake-whisper","installed":true}],' +
        '"tts":[{"name":"fake-piper","voices":[{"name":"en_US-test-low"}]}]}', None);
    end
    else if EvType = 'synthesize' then
    begin
      AudioJson := '{"rate":' + IntToStr(Rate) + ',"width":' + IntToStr(Width) +
        ',"channels":' + IntToStr(Channels) + ',"timestamp":0}';
      SendEv(IO, 'x-noise', '{"n":1}', Pattern(300, 9));
      if Behaviour <> bhNoAudioStart then
        SendEv(IO, 'audio-start', AudioJson, None);
      SendEv(IO, 'audio-chunk', AudioJson, Pattern(1000, 1));
      SendEv(IO, 'audio-chunk', AudioJson, Pattern(2000, 2));
      SendEv(IO, 'audio-chunk', AudioJson, Pattern(500, 3));
      SendEv(IO, 'audio-stop', '{"timestamp":79}', None);
    end
    else if EvType = 'audio-stop' then
    begin
      { a streaming server says these first; only the transcript counts }
      SendEv(IO, 'transcript-start', '{"language":"en"}', None);
      SendEv(IO, 'transcript-chunk', '{"text":"h"}', None);
      SendEv(IO, 'transcript-stop', '', None);
      SendEv(IO, 'transcript', '{"text":" h\u00e9llo ' + EAcute + ' world ","language":"en"}', None);
    end;
  finally
    D.Free;
    H.Free;
  end;
end;

{ ---- WAV helpers --------------------------------------------------------- }

procedure PutU32(S: TStream; V: Cardinal); begin S.WriteBuffer(V, 4); end;
procedure PutU16(S: TStream; V: Word); begin S.WriteBuffer(V, 2); end;
procedure PutTag(S: TStream; const T: AnsiString); begin S.WriteBuffer(T[1], 4); end;

(* A WAV holding Data. Format is the format tag (1 PCM, 3 float). Extra
   puts an odd-sized LIST chunk before the audio, as recorders do. *)
function MakeWav(Rate, Channels, Bits, Format: Integer; const Data: TIdBytes; Extra: Boolean): TMemoryStream;
var
  B8: Byte;
begin
  Result := TMemoryStream.Create;
  PutTag(Result, 'RIFF'); PutU32(Result, 36 + Length(Data)); PutTag(Result, 'WAVE');
  PutTag(Result, 'fmt '); PutU32(Result, 16);
  PutU16(Result, Format);
  PutU16(Result, Channels); PutU32(Result, Rate);
  PutU32(Result, Rate * Channels * (Bits div 8)); PutU16(Result, Channels * (Bits div 8)); PutU16(Result, Bits);
  if Extra then
  begin
    PutTag(Result, 'LIST'); PutU32(Result, 5); PutTag(Result, 'INFO');
    B8 := 0;
    Result.WriteBuffer(B8, 1);
    Result.WriteBuffer(B8, 1);   { the pad byte of an odd-sized chunk }
  end;
  PutTag(Result, 'data'); PutU32(Result, Length(Data));
  if Length(Data) > 0 then Result.WriteBuffer(Data[0], Length(Data));
  Result.Position := 0;
end;

function U32At(M: TMemoryStream; Offset: Integer): Cardinal;
begin
  Result := 0;
  Move((PByte(M.Memory) + Offset)^, Result, 4);
end;

function U16At(M: TMemoryStream; Offset: Integer): Integer;
var
  W: Word;
begin
  W := 0;
  Move((PByte(M.Memory) + Offset)^, W, 2);
  Result := W;
end;

function TagIs(M: TMemoryStream; Offset: Integer; const T: AnsiString): Boolean;
begin
  Result := CompareMem(PByte(M.Memory) + Offset, @T[1], 4);
end;

function SameAsStream(const B: TIdBytes; M: TMemoryStream; Offset: Integer): Boolean;
begin
  Result := (M.Size - Offset = Length(B)) and
    ((Length(B) = 0) or CompareMem(PByte(M.Memory) + Offset, @B[0], Length(B)));
end;

{ ---- the tests ----------------------------------------------------------- }

const
  Loopback = '127.0.0.1';
  StyleNames: array[TStyle] of string = ('block', 'inline', 'mixed');

procedure TestParseAddress;
var
  H: string;
  P: Integer;
begin
  ExpectTrue(WyomingParseAddress('localhost:10200', 1, H, P) and (H = 'localhost') and (P = 10200), 'host:port');
  ExpectTrue(WyomingParseAddress(' tcp://piper.lan:10200/ ', 1, H, P) and (H = 'piper.lan') and (P = 10200), 'tcp://host:port/');
  ExpectTrue(WyomingParseAddress('TCP://10.0.0.5:7', 1, H, P) and (H = '10.0.0.5') and (P = 7), 'TCP:// in capitals');
  ExpectTrue(WyomingParseAddress('whisper', WyomingDefaultSTTPort, H, P) and (H = 'whisper') and (P = 10300), 'a bare host gets the default port');
  ExpectTrue(WyomingParseAddress('[::1]:10300', 1, H, P) and (H = '::1') and (P = 10300), '[v6]:port');
  ExpectTrue(WyomingParseAddress('tcp://[fe80::2]', 10200, H, P) and (H = 'fe80::2') and (P = 10200), '[v6] with the default port');
  ExpectTrue(WyomingParseAddress('fe80::2', 10200, H, P) and (H = 'fe80::2') and (P = 10200), 'a bare v6 address');
  ExpectTrue(not WyomingParseAddress('', 10200, H, P), 'empty is refused');
  ExpectTrue(not WyomingParseAddress('host:', 10200, H, P), 'an empty port is refused');
  ExpectTrue(not WyomingParseAddress('host:abc', 10200, H, P), 'a port in letters is refused');
  ExpectTrue(not WyomingParseAddress('host:70000', 10200, H, P), 'a port out of range is refused');
  ExpectTrue(not WyomingParseAddress('host', 0, H, P), 'no port and no default is refused');
  ExpectTrue(not WyomingParseAddress(':10200', 1, H, P), 'no host is refused');
  ExpectTrue(not WyomingParseAddress('unix:///tmp/wyoming.sock', 1, H, P), 'unix:// is refused');
  ExpectTrue(not WyomingParseAddress('stdio://', 1, H, P), 'stdio:// is refused');
  ExpectTrue((H = '') and (P = 0), 'a refused address leaves nothing behind');
  WriteLn('  ok: addresses');
end;

procedure TestDescribe(F: TFake);
var
  S: TStyle;
  Info, Err: string;
  J, Item: TJsonObject;
  Arr: TJsonArray;
begin
  for S := Low(TStyle) to High(TStyle) do
  begin
    F.Reset; F.Style := S; F.Behaviour := bhNormal;
    ExpectTrue(WyomingDescribe(Loopback, F.Port, 5000, Info, Err), 'describe (' + StyleNames[S] + '): ' + Err);
    ExpectEq(Err, '', 'describe leaves Err empty');
    ExpectEq(F.Events, 'describe', 'describe sends one describe event');
    ExpectInt(F.Versions, 1, 'the event carries the protocol version');
    J := JsonTryParse(Info);
    ExpectTrue(J <> nil, 'the info is a JSON object (' + StyleNames[S] + '): ' + Info);
    if J <> nil then
    begin
      Arr := J.ChildArray('asr');
      ExpectTrue((Arr <> nil) and (Arr.Count = 1), 'info has the asr program (' + StyleNames[S] + ')');
      if (Arr <> nil) and (Arr.Count = 1) then
      begin
        Item := Arr.ItemObject(0);
        ExpectEq(Item.GetStr('name'), 'fake-whisper', 'the asr program''s name');
        ExpectTrue(Item.GetBool('installed'), 'a boolean in the info survives');
        Item.Free;
      end;
      Arr.Free;
      Arr := J.ChildArray('tts');
      ExpectTrue((Arr <> nil) and (Arr.Count = 1), 'info has the tts program (' + StyleNames[S] + ')');
      Arr.Free;
      { mixed: what only the header line said is kept beside the block's }
      if S = stMixed then
      begin
        ExpectInt(J.GetInt('inline_only'), 7, 'data in the line and in the block are merged');
        ExpectTrue(SameText8(J.GetStr('inline_note'), 'caf' + EAcute), 'and an accent in the line''s data survives the merge');
      end
      else
        ExpectTrue(not J.Has('inline_only'), 'nothing is invented');
      J.Free;
    end;
  end;
  WriteLn('  ok: describe, in all three header styles');
end;

procedure TestSynthesize(F: TFake);
var
  S: TStyle;
  W: TMemoryStream;
  Err, Text: string;
  Want: TIdBytes;
  Ok: Boolean;
begin
  SetLength(Want, 0);
  Append(Want, Pattern(1000, 1));
  Append(Want, Pattern(2000, 2));
  Append(Want, Pattern(500, 3));
  Text := 'Caf' + EAcute + ' "quoted" \ line'#10'two';
  for S := Low(TStyle) to High(TStyle) do
  begin
    F.Reset; F.Style := S; F.Behaviour := bhNormal;
    case S of
      stBlock:  begin F.Rate := 22050; F.Width := 2; F.Channels := 1; end;
      stInline: begin F.Rate := 48000; F.Width := 2; F.Channels := 2; end;
      stMixed:  begin F.Rate := 16000; F.Width := 1; F.Channels := 1; end;
    end;
    W := TMemoryStream.Create;
    try
      Ok := WyomingSynthesize(Loopback, F.Port, Text, 'en_US-test-low', 5000, W, Err);
      ExpectTrue(Ok, 'synthesize (' + StyleNames[S] + '): ' + Err);
      ExpectEq(F.Events, 'synthesize', 'synthesize sends one event');
      ExpectTrue(SameText8(F.SynthText, Text), 'the text arrives as it was given, accents, quotes and newline included: ' + HexOf(F.SynthText));
      ExpectEq(F.SynthVoice, 'en_US-test-low', 'the voice name is sent');
      if Ok then
      begin
        ExpectInt(W.Size, 44 + 3500, 'the WAV is a header and the three chunks (' + StyleNames[S] + ')');
        if W.Size >= 44 then
        begin
          ExpectTrue(TagIs(W, 0, 'RIFF') and TagIs(W, 8, 'WAVE') and TagIs(W, 12, 'fmt ') and TagIs(W, 36, 'data'), 'the RIFF tags');
          ExpectInt(U32At(W, 4), 36 + 3500, 'RIFF size');
          ExpectInt(U32At(W, 16), 16, 'fmt size');
          ExpectInt(U16At(W, 20), 1, 'format is PCM');
          ExpectInt(U16At(W, 22), F.Channels, 'channels are the server''s (' + StyleNames[S] + ')');
          ExpectInt(U32At(W, 24), F.Rate, 'rate is the server''s (' + StyleNames[S] + ')');
          ExpectInt(U32At(W, 28), F.Rate * F.Channels * F.Width, 'byte rate');
          ExpectInt(U16At(W, 32), F.Channels * F.Width, 'block align');
          ExpectInt(U16At(W, 34), F.Width * 8, 'bits are the server''s width (' + StyleNames[S] + ')');
          ExpectInt(U32At(W, 40), 3500, 'data size');
          ExpectTrue(SameAsStream(Want, W, 44), 'the audio is the chunks in order, byte for byte (' + StyleNames[S] + ')');
        end;
      end;
    finally
      W.Free;
    end;
  end;

  { no voice asked for: none sent, so the server uses its own }
  F.Reset; F.Style := stBlock; F.Behaviour := bhNormal;
  W := TMemoryStream.Create;
  try
    ExpectTrue(WyomingSynthesize(Loopback, F.Port, 'hello', '', 5000, W, Err), 'synthesize with no voice: ' + Err);
    ExpectTrue(not F.HasVoice, 'no voice object is sent when no voice is named');
  finally
    W.Free;
  end;

  { a server that goes straight to the chunks still says the format in each }
  F.Reset; F.Style := stInline; F.Behaviour := bhNoAudioStart;
  F.Rate := 24000; F.Width := 2; F.Channels := 1;
  W := TMemoryStream.Create;
  try
    ExpectTrue(WyomingSynthesize(Loopback, F.Port, 'hello', '', 5000, W, Err), 'synthesize without audio-start: ' + Err);
    if W.Size >= 44 then
      ExpectInt(U32At(W, 24), 24000, 'the rate comes from the chunks when there is no audio-start');
    ExpectTrue(SameAsStream(Want, W, 44), 'and the audio is whole');
  finally
    W.Free;
  end;

  { the WAV goes where the stream is, after what is already there }
  F.Reset; F.Style := stBlock; F.Behaviour := bhNormal;
  F.Rate := 22050; F.Width := 2; F.Channels := 1;
  W := TMemoryStream.Create;
  try
    W.WriteBuffer(Want[0], 10);
    ExpectTrue(WyomingSynthesize(Loopback, F.Port, 'hello', '', 5000, W, Err), 'synthesize into a used stream: ' + Err);
    ExpectInt(W.Size, 10 + 44 + 3500, 'the WAV is appended at the stream''s position');
  finally
    W.Free;
  end;

  W := TMemoryStream.Create;
  try
    ExpectTrue(not WyomingSynthesize(Loopback, F.Port, '   ', '', 5000, W, Err) and Has(Err, 'no text'), 'empty text is refused: ' + Err);
    ExpectInt(W.Size, 0, 'and nothing is written');
  finally
    W.Free;
  end;
  WriteLn('  ok: synthesize, in all three header styles');
end;

procedure TestTranscribe(F: TFake);
var
  S: TStyle;
  W: TMemoryStream;
  Audio: TIdBytes;
  Text, Err, Want: string;
  Ok: Boolean;
begin
  Want := 'h' + EAcute + 'llo ' + EAcute + ' world';
  { 16 kHz mono 16-bit: 5000 frames, so five chunks of at most 1024 frames }
  Audio := Pattern(10000, 5);
  for S := Low(TStyle) to High(TStyle) do
  begin
    F.Reset; F.Style := S; F.Behaviour := bhNormal;
    W := MakeWav(16000, 1, 16, 1, Audio, True);
    try
      Ok := WyomingTranscribe(Loopback, F.Port, W, 'en', 5000, Text, Err);
      ExpectTrue(Ok, 'transcribe (' + StyleNames[S] + '): ' + Err);
      ExpectTrue(SameText8(Text, Want), 'the transcript, trimmed, accents whole (' + StyleNames[S] + '): "' + Text + '"');
      ExpectEq(F.Events, 'transcribe,audio-start,audio-chunk,audio-chunk,audio-chunk,audio-chunk,audio-chunk,audio-stop',
        'the events, in order');
      ExpectInt(F.Versions, 8, 'every event carries the protocol version');
      ExpectTrue(F.HasLanguage, 'the language is sent');
      ExpectEq(F.Language, 'en', 'the language');
      ExpectInt(F.StartRate, 16000, 'audio-start rate');
      ExpectInt(F.StartWidth, 2, 'audio-start width, in bytes');
      ExpectInt(F.StartChannels, 1, 'audio-start channels');
      ExpectTrue(F.ChunkFormatsOk, 'every chunk repeats the format');
      ExpectInt(F.ChunkCount, 5, 'chunk count');
      ExpectInt(F.MaxChunk, 2048, 'a chunk is at most 1024 frames');
      ExpectInt(F.StopTimestamp, 312, 'audio-stop says how long the audio was, in ms');
      ExpectTrue(SameAsStream(Audio, F.Pcm, 0), 'the server got the PCM, all of it and only it (' + StyleNames[S] + ')');
    finally
      W.Free;
    end;
  end;

  { no language: the member is left out, so the server picks }
  F.Reset; F.Style := stBlock; F.Behaviour := bhNormal;
  W := MakeWav(44100, 2, 16, 1, Pattern(4410, 6), False);
  try
    ExpectTrue(WyomingTranscribe(Loopback, F.Port, W, '', 5000, Text, Err), 'transcribe with no language: ' + Err);
    ExpectTrue(not F.HasLanguage, 'no language member is sent when none is given');
    ExpectInt(F.StartRate, 44100, 'the WAV''s own rate is passed on');
    ExpectInt(F.StartChannels, 2, 'and its channel count');
    { 4410 bytes is 1102 whole stereo frames and two bytes over }
    ExpectInt(F.Pcm.Size, 4408, 'half a frame at the end is not sent');
    ExpectInt(F.ChunkCount, 2, 'stereo chunks are 1024 frames too');
    ExpectInt(F.MaxChunk, 4096, 'which is 4096 bytes of 16-bit stereo');
  finally
    W.Free;
  end;

  { audio that is not something a Wyoming server takes never leaves }
  F.Reset;
  W := MakeWav(16000, 1, 32, 3, Pattern(400, 7), False);
  try
    ExpectTrue(not WyomingTranscribe(Loopback, F.Port, W, '', 5000, Text, Err) and Has(Err, 'PCM'), 'a float WAV is refused: ' + Err);
  finally
    W.Free;
  end;
  W := TMemoryStream.Create;
  try
    W.WriteBuffer(Audio[0], 200);
    W.Position := 0;
    ExpectTrue(not WyomingTranscribe(Loopback, F.Port, W, '', 5000, Text, Err) and Has(Err, 'not a WAV'), 'bytes that are no WAV are refused: ' + Err);
  finally
    W.Free;
  end;
  ExpectEq(F.Events, '', 'and the server was never bothered');
  WriteLn('  ok: transcribe, in all three header styles');
end;

procedure TestServerError(F: TFake);
var
  S: TStyle;
  W: TMemoryStream;
  Info, Text, Err: string;
begin
  for S := Low(TStyle) to High(TStyle) do
  begin
    F.Reset; F.Style := S; F.Behaviour := bhError;
    W := TMemoryStream.Create;
    try
      ExpectTrue(not WyomingSynthesize(Loopback, F.Port, 'hello', 'nobody', 5000, W, Err), 'an error event fails synthesize');
      ExpectEq(Err, 'The Wyoming server reported an error: voice not found: nobody', 'the server''s words reach the person (' + StyleNames[S] + ')');
      ExpectInt(W.Size, 0, 'nothing is written on an error');
    finally
      W.Free;
    end;
  end;
  F.Reset; F.Style := stBlock;
  ExpectTrue(not WyomingDescribe(Loopback, F.Port, 5000, Info, Err) and Has(Err, 'voice not found: nobody'), 'an error event fails describe: ' + Err);
  ExpectEq(Info, '', 'and leaves no info');
  W := MakeWav(16000, 1, 16, 1, Pattern(3200, 8), False);
  try
    ExpectTrue(not WyomingTranscribe(Loopback, F.Port, W, 'en', 5000, Text, Err) and Has(Err, 'voice not found: nobody'), 'an error event fails transcribe: ' + Err);
    ExpectEq(Text, '', 'and leaves no text');
  finally
    W.Free;
  end;
  WriteLn('  ok: a server''s error event');
end;

procedure TestUnreachable;
var
  F: TFake;
  DeadPort: Integer;
  W: TMemoryStream;
  Info, Text, Err, Want: string;
begin
  { a port that was free a moment ago and has nobody on it now }
  F := TFake.Create;
  DeadPort := F.Port;
  F.Free;
  Want := 'Could not connect to the Wyoming server at 127.0.0.1:' + IntToStr(DeadPort) + '.';
  ExpectTrue(not WyomingDescribe(Loopback, DeadPort, 3000, Info, Err), 'describe to nobody fails');
  ExpectEq(Err, Want, 'connection refused, in words');
  W := TMemoryStream.Create;
  try
    ExpectTrue(not WyomingSynthesize(Loopback, DeadPort, 'hello', '', 3000, W, Err), 'synthesize to nobody fails');
    ExpectEq(Err, Want, 'connection refused, in words');
  finally
    W.Free;
  end;
  W := MakeWav(16000, 1, 16, 1, Pattern(3200, 8), False);
  try
    ExpectTrue(not WyomingTranscribe(Loopback, DeadPort, W, '', 3000, Text, Err), 'transcribe to nobody fails');
    ExpectEq(Err, Want, 'connection refused, in words');
  finally
    W.Free;
  end;
  ExpectTrue(not WyomingDescribe('', 10200, 3000, Info, Err) and Has(Err, 'No Wyoming server address'), 'no host: ' + Err);
  ExpectTrue(not WyomingDescribe(Loopback, 0, 3000, Info, Err) and Has(Err, 'not a port'), 'port 0: ' + Err);
  WriteLn('  ok: nobody listening');
end;

procedure TestTimeout(F: TFake);
const
  LimitMs = 700;
var
  W: TMemoryStream;
  Info, Text, Err: string;
  T0: TIdTicks;
  Took: Int64;
begin
  F.Reset; F.Style := stBlock; F.Behaviour := bhSilent;

  T0 := Ticks64;
  ExpectTrue(not WyomingDescribe(Loopback, F.Port, LimitMs, Info, Err), 'describe to a silent server fails');
  Took := GetElapsedTicks64(T0);
  ExpectEq(Err, 'The Wyoming server at 127.0.0.1:' + IntToStr(F.Port) + ' did not answer within 1 second.', 'the timeout, in words');
  ExpectTrue((Took >= LimitMs - 50) and (Took <= 2 * LimitMs), 'describe gave up after about ' + IntToStr(LimitMs) + ' ms, not ' + IntToStr(Took));

  T0 := Ticks64;
  W := TMemoryStream.Create;
  try
    ExpectTrue(not WyomingSynthesize(Loopback, F.Port, 'hello', '', LimitMs, W, Err) and Has(Err, 'did not answer'), 'synthesize to a silent server: ' + Err);
  finally
    W.Free;
  end;
  Took := GetElapsedTicks64(T0);
  ExpectTrue((Took >= LimitMs - 50) and (Took <= 2 * LimitMs), 'synthesize gave up after about ' + IntToStr(LimitMs) + ' ms, not ' + IntToStr(Took));

  T0 := Ticks64;
  W := MakeWav(16000, 1, 16, 1, Pattern(64000, 8), False);
  try
    ExpectTrue(not WyomingTranscribe(Loopback, F.Port, W, '', LimitMs, Text, Err) and Has(Err, 'did not answer'), 'transcribe to a silent server: ' + Err);
  finally
    W.Free;
  end;
  Took := GetElapsedTicks64(T0);
  ExpectTrue((Took >= LimitMs - 50) and (Took <= 2 * LimitMs), 'transcribe gave up after about ' + IntToStr(LimitMs) + ' ms, not ' + IntToStr(Took));
  ExpectInt(F.Pcm.Size, 64000, 'the silent server did get the audio');
  WriteLn('  ok: a server that never answers');
end;

procedure TestBrokenServers(F: TFake);
var
  Info, Err: string;
  T0: TIdTicks;
begin
  F.Reset; F.Style := stBlock; F.Behaviour := bhHangUp;
  T0 := Ticks64;
  ExpectTrue(not WyomingDescribe(Loopback, F.Port, 5000, Info, Err), 'a server that hangs up fails describe');
  ExpectEq(Err, 'The Wyoming server at 127.0.0.1:' + IntToStr(F.Port) + ' closed the connection before it answered.', 'the hang-up, in words');
  ExpectTrue(GetElapsedTicks64(T0) < 3000, 'a hang-up is noticed at once, not at the timeout');

  F.Reset; F.Behaviour := bhGarbage;
  ExpectTrue(not WyomingDescribe(Loopback, F.Port, 5000, Info, Err) and Has(Err, 'not Wyoming'), 'a server that is something else: ' + Err);
  WriteLn('  ok: a server that hangs up, and one that is not Wyoming');
end;

var
  Fake: TFake;
begin
  TestParseAddress;
  Fake := TFake.Create;
  try
    TestDescribe(Fake);
    TestSynthesize(Fake);
    TestTranscribe(Fake);
    TestServerError(Fake);
    TestTimeout(Fake);
    TestBrokenServers(Fake);
  finally
    Fake.Free;
  end;
  TestUnreachable;
  if Failures = 0 then
    WriteLn('wyoming_tests: OK')
  else
  begin
    WriteLn('wyoming_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
