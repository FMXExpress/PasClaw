(*
  PasClaw.TTS.Windows - the voices built into Windows, for reading aloud.

  PasClaw.TTS's "windows" engine. Windows ships a speech synthesiser (SAPI 5)
  and at least one voice ("Microsoft David", "Microsoft Zira", and whatever
  language packs added), so on a PasClaw that runs on Windows a reply can be
  read aloud with no key, no download and nothing sent anywhere.

  The synthesiser speaks into a WAV file (22 kHz, 16-bit, mono), which is
  what the gateway's POST /v1/tts hands back. It is driven through its
  automation objects, SAPI.SpVoice and SAPI.SpFileStream:

    stream.Format.Type := 22 kHz 16-bit mono
    stream.Open(file, create-for-write)
    voice.AudioOutputStream := stream        (set by reference)
    voice.Voice := the chosen voice's token  (set by reference)
    voice.Speak(text, not-XML)               (returns when it is all said)
    stream.Close

  The two "set by reference" properties are why this talks to IDispatch
  itself (PutRef) instead of assigning through a Variant: SAPI declares them
  as propputref only, and a plain late-bound assignment is a property put.

  Everywhere but Windows this unit says there are no such voices.
*)
unit PasClaw.TTS.Windows;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils;      { TStringArray, for Delphi }

{ The installed voices' names, as Windows describes them ("Microsoft David
  Desktop - English (United States)"). Empty anywhere but Windows, and on a
  Windows with no speech synthesiser. Asked of Windows once a minute at most. }
function WindowsVoices: TStringArray;

{ Whether this machine can speak with Windows voices: it has at least one. }
function WindowsVoicesAvailable: Boolean;

(* A PasClaw string as Windows wants it (UTF-16), and one of Windows'
   back. Public for tests. *)
function TTSToWide(const S: string): WideString;
function TTSFromWide(const W: WideString): string;

(* Speak Text with the voice called VoiceName ('' or a name that is not
   installed: the system's default voice) into Audio, as a WAV file. False
   with Err, in words for a person, when it could not. Blocks until the
   text is spoken, which is far faster than real time. *)
function WindowsSpeak(const Text, VoiceName: string; Audio: TStream;
  out Err: string): Boolean;

implementation

{$IFDEF MSWINDOWS}

uses
  Windows, ActiveX, ComObj, Variants, SyncObjs, DateUtils;

(* PasClaw's strings to Windows' and back. Under Free Pascal a string here
   holds UTF-8 bytes whatever the system code page is, and a plain cast to
   WideString would read them as that code page's ("é" spoken as two odd
   letters on a Western Windows, far worse on others); under Delphi a
   string is UTF-16 already. *)
function TTSToWide(const S: string): WideString;
begin
  {$IFDEF FPC}
  Result := UTF8Decode(RawByteString(S));
  {$ELSE}
  Result := S;
  {$ENDIF}
end;

function TTSFromWide(const W: WideString): string;
begin
  {$IFDEF FPC}
  Result := string(UTF8Encode(W));
  {$ELSE}
  Result := W;
  {$ENDIF}
end;


const
  SAFT22kHz16BitMono  = 22;
  SSFMCreateForWrite  = 3;
  SVSFIsNotXML        = 16;     { a "<" in a reply is text, not markup }

var
  Lock: TCriticalSection;
  Cached: TStringArray;
  CachedAt: TDateTime = 0;
  HaveCache: Boolean = False;

(* obj.Name := Value, by reference (DISPATCH_PROPERTYPUTREF). *)
procedure PutRef(const Obj: IDispatch; const Name: WideString; const Value: IDispatch);
var
  NamePtr: PWideChar;
  DispId, PutId: TDispID;
  Params: TDispParams;
  Arg: OleVariant;
  ExcepInfo: TExcepInfo;
  ArgErr: Cardinal;
  Hr: HResult;
begin
  NamePtr := PWideChar(Name);
  OleCheck(Obj.GetIDsOfNames(GUID_NULL, @NamePtr, 1, LOCALE_USER_DEFAULT, @DispId));
  Arg := Value;
  PutId := DISPID_PROPERTYPUT;
  FillChar(Params, SizeOf(Params), 0);
  Params.rgvarg := @Arg;
  Params.cArgs := 1;
  Params.rgdispidNamedArgs := @PutId;
  Params.cNamedArgs := 1;
  FillChar(ExcepInfo, SizeOf(ExcepInfo), 0);
  ArgErr := 0;
  Hr := Obj.Invoke(DispId, GUID_NULL, LOCALE_USER_DEFAULT, DISPATCH_PROPERTYPUTREF,
                   Params, nil, @ExcepInfo, @ArgErr);
  { the exception record's field names differ between the two compilers'
    headers, so the reason given is the call's own }
  if Hr = DISP_E_EXCEPTION then
    raise Exception.Create('the speech synthesiser refused ' + string(Name));
  OleCheck(Hr);
end;

(* COM on this thread for the length of one call: the gateway's request
   threads come and go. True when this call has to undo it. *)
function EnterCom: Boolean;
var
  Hr: HResult;
begin
  Hr := CoInitializeEx(nil, COINIT_MULTITHREADED);
  { S_OK or S_FALSE: ours to balance. RPC_E_CHANGED_MODE: the thread already
    has COM in the other mode, which works for these objects too. }
  Result := Succeeded(Hr);
end;

(* Every OleVariant of a SAPI call lives in one of the two *Com routines
   below, never in the routine that calls CoUninitialize. A chained
   late-bound call -- Tokens.Item(I).GetDescription(0), Stream.Format.&Type
   -- leaves hidden OleVariant temporaries that the compiler finalizes only
   in the routine's epilogue; setting the named variables to Unassigned
   does not reach them. In the routine that also undid COM, that epilogue
   ran after CoUninitialize had unloaded sapi.dll, and VariantClear's
   Release on the dead object was an access violation in oleaut32.dll: the
   gateway answered 500 to GET and POST /v1/tts once the "windows" engine
   was chosen. Here the worker returns -- every temporary released -- while
   COM is still up. *)
function ListVoicesCom: TStringArray;
var
  Voice, Tokens: OleVariant;
  I, N: Integer;
begin
  SetLength(Result, 0);
  try
    Voice := CreateOleObject('SAPI.SpVoice');
    Tokens := Voice.GetVoices('', '');
    N := Tokens.Count;
    SetLength(Result, N);
    for I := 0 to N - 1 do
      Result[I] := Trim(TTSFromWide(WideString(Tokens.Item(I).GetDescription(0))));
  except
    { no synthesiser on this Windows: no voices }
    SetLength(Result, 0);
  end;
end;

function ListVoices: TStringArray;
var
  Undo: Boolean;
begin
  Undo := EnterCom;
  try
    Result := ListVoicesCom;
  finally
    if Undo then CoUninitialize;
  end;
end;

function WindowsVoices: TStringArray;
begin
  Lock.Acquire;
  try
    if (not HaveCache) or (SecondsBetween(Now, CachedAt) > 60) then
    begin
      Cached := ListVoices;
      CachedAt := Now;
      HaveCache := True;
    end;
    Result := Copy(Cached, 0, Length(Cached));
  finally
    Lock.Release;
  end;
end;

function WindowsVoicesAvailable: Boolean;
begin
  Result := Length(WindowsVoices) > 0;
end;

function TempWavName: string;
var
  Buf: array[0..MAX_PATH] of Char;
  Dir: string;
begin
  SetString(Dir, Buf, GetTempPath(MAX_PATH, Buf));
  if Dir = '' then Dir := '.\';
  Result := IncludeTrailingPathDelimiter(Dir) + Format('pasclaw-tts-%d-%d-%d.wav',
    [GetCurrentProcessId, GetCurrentThreadId, GetTickCount]);
end;

{ The SAPI half of WindowsSpeak: writes FileName, or says why not in Err.
  A routine of its own for the reason given above ListVoicesCom. }
procedure SpeakToFileCom(const Text, VoiceName, FileName: string; out Err: string);
var
  Voice, Stream, Tokens, Tok: OleVariant;
  Step: string;
  I: Integer;
  Opened: Boolean;
begin
  Err := '';
  Opened := False;
  try
    Step := 'starting the synthesiser';
    Voice := CreateOleObject('SAPI.SpVoice');
    if Trim(VoiceName) <> '' then
    try
      Tokens := Voice.GetVoices('', '');
      for I := 0 to Tokens.Count - 1 do
      begin
        Tok := Tokens.Item(I);
        if SameText(Trim(TTSFromWide(WideString(Tok.GetDescription(0)))), Trim(VoiceName)) then
        begin
          PutRef(IDispatch(Voice), 'Voice', IDispatch(Tok));
          Break;
        end;
      end;
    except
      { a voice that will not be chosen leaves the default one speaking }
    end;
    Step := 'opening the audio file';
    Stream := CreateOleObject('SAPI.SpFileStream');
    Stream.Format.&Type := SAFT22kHz16BitMono;    { & : Type is a keyword }
    Stream.Open(TTSToWide(FileName), SSFMCreateForWrite, False);
    Opened := True;
    Step := 'pointing the voice at the file';
    PutRef(IDispatch(Voice), 'AudioOutputStream', IDispatch(Stream));
    Step := 'speaking';
    Voice.Speak(TTSToWide(Text), SVSFIsNotXML);
    Step := 'closing the audio file';
    Stream.Close;
    Opened := False;
  except
    on E: Exception do
    begin
      Err := 'Windows could not speak it (' + Step + '): ' + E.Message;
      if Opened then
        try Stream.Close; except end;
    end;
  end;
end;

function WindowsSpeak(const Text, VoiceName: string; Audio: TStream;
  out Err: string): Boolean;
var
  FileName: string;
  F: TFileStream;
  Undo: Boolean;
begin
  Result := False;
  Err := '';
  FileName := TempWavName;
  Undo := EnterCom;
  try
    SpeakToFileCom(Text, VoiceName, FileName, Err);
  finally
    if Undo then CoUninitialize;
  end;
  try
    if (Err = '') and FileExists(FileName) then
    begin
      F := TFileStream.Create(FileName, fmOpenRead or fmShareDenyWrite);
      try
        { more than the 44-byte header: something was said }
        if F.Size > 44 then
        begin
          Audio.CopyFrom(F, F.Size);
          Result := True;
        end
        else
          Err := 'Windows spoke nothing for that text.';
      finally
        F.Free;
      end;
    end
    else if Err = '' then
      Err := 'Windows wrote no audio file.';
  finally
    if FileExists(FileName) then SysUtils.DeleteFile(FileName);
  end;
end;

initialization
  Lock := TCriticalSection.Create;
finalization
  Lock.Free;

{$ELSE}

(* PasClaw's strings to Windows' and back. Under Free Pascal a string here
   holds UTF-8 bytes whatever the system code page is, and a plain cast to
   WideString would read them as that code page's ("é" spoken as two odd
   letters on a Western Windows, far worse on others); under Delphi a
   string is UTF-16 already. *)
function TTSToWide(const S: string): WideString;
begin
  {$IFDEF FPC}
  Result := UTF8Decode(RawByteString(S));
  {$ELSE}
  Result := S;
  {$ENDIF}
end;

function TTSFromWide(const W: WideString): string;
begin
  {$IFDEF FPC}
  Result := string(UTF8Encode(W));
  {$ELSE}
  Result := W;
  {$ENDIF}
end;

function WindowsVoices: TStringArray;
begin
  SetLength(Result, 0);
end;

function WindowsVoicesAvailable: Boolean;
begin
  Result := False;
end;

function WindowsSpeak(const Text, VoiceName: string; Audio: TStream;
  out Err: string): Boolean;
begin
  Result := False;
  Err := 'Windows voices are only there when PasClaw runs on Windows.';
end;

{$ENDIF}

end.
