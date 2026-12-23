(*
  PasClaw.Client.LocalModel.Llama - the engine that runs a GGUF model in
  this process: llama.cpp through Embarcadero's llama-cpp-delphi bindings
  (src/pkg/vendor/llama-cpp-delphi), adapted from localpal's engine.

  It exists in the 64-bit Windows build made with Delphi only. Everywhere
  else -- Win32, macOS, Linux, Free Pascal -- LocalEngineSupported is False
  and CreateLlamaEngine returns nil: the bindings need Delphi, the DLLs are
  64-bit Windows ones, and none of it is compiled in.

  What localpal learned and this keeps:
    - llama.dll finds its own DLLs only if their folder is the DLL
      directory (SetDllDirectory) before it is loaded;
    - a named chat format is always set: the bindings' fallback for a
      template they do not recognise is a Jinja formatter that is not
      written and raises at the first message;
    - llama.cpp prints the whole GGUF header on every load unless its log
      callback is replaced;
    - the usage numbers of a non-streamed completion are not to be trusted:
      prompt tokens are counted with the model's own tokenizer, reply
      tokens are the pieces streamed, speeds come from the clock.

  The llama.cpp DLLs are not part of PasClaw. See docs/local-models.md.
*)
unit PasClaw.Client.LocalModel.Llama;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

{$IF Defined(MSWINDOWS) and Defined(CPUX64) and not Defined(FPC)}
  {$DEFINE PASCLAW_LLAMA}
{$IFEND}

interface

uses
  PasClaw.Client.LocalModel.Host;

(* True in the build that has the engine: Delphi, 64-bit Windows. *)
function LocalEngineSupported: Boolean;
(* The llama.cpp engine, or nil where LocalEngineSupported is False. *)
function CreateLlamaEngine: TLocalEngine;

implementation

{$IFDEF PASCLAW_LLAMA}

uses
  Winapi.Windows,
  System.SysUtils, System.Classes, System.Variants, System.Diagnostics,
  LlamaCpp.Llama,
  LlamaCpp.Common.Settings,
  LlamaCpp.Common.Chat.Types,
  LlamaCpp.Api.Llama,
  LlamaCpp.Api.Ggml,
  LlamaCpp.Api.Llava,
  LlamaCpp.CType.Ggml,
  LlamaCpp.Common.Chat.Completion.Collection,
  PasClaw.Client.LocalModel;

type
  TLlamaLocalEngine = class(TLocalEngine)
  private
    class var FLibDir: string;       { the folder the DLLs were loaded from }
    class var FLogQuiet: Boolean;
  private
    FLlama: TLlama;
    procedure LoadLibraries(const Dir: string; Quiet: Boolean);
  public
    destructor Destroy; override;
    function EngineName: string; override;
    procedure Load(const ModelPath: string; const Opts: TLocalLoadOptions); override;
    procedure Unload; override;
    function Loaded: Boolean; override;
    function CountTokens(const Text: string): Integer; override;
    function Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
      Temperature: Double; OnPiece: TLocalPieceProc;
      out Stats: TLocalGenStats): string; override;
  end;

(* llama.cpp's own log, dropped. *)
procedure QuietLlamaLog(level: TGgmlLogLevel; const text: PAnsiChar;
  user_data: pointer); cdecl;
begin
end;

function LocalEngineSupported: Boolean;
begin
  Result := True;
end;

function CreateLlamaEngine: TLocalEngine;
begin
  Result := TLlamaLocalEngine.Create;
end;

destructor TLlamaLocalEngine.Destroy;
begin
  Unload;
  inherited;
end;

function TLlamaLocalEngine.EngineName: string;
begin
  Result := 'llama.cpp ' + LOCAL_DLL_LLAMA_BUILD;
end;

procedure TLlamaLocalEngine.LoadLibraries(const Dir: string; Quiet: Boolean);
var
  Check: TLocalDllCheck;
  D: string;
begin
  if FLibDir <> '' then
  begin
    { DLLs stay loaded for the life of the process: a different folder
      takes a restart, and saying so beats loading a second llama.dll }
    if not SameText(ExcludeTrailingPathDelimiter(FLibDir), ExcludeTrailingPathDelimiter(Dir)) then
      raise ELocalModel.Create('The llama.cpp DLLs are already loaded from ' + FLibDir +
        '. Restart Studio to use the ones in ' + Dir + '.');
    Exit;
  end;
  Check := CheckLlamaDir(Dir);
  if not Check.Ok then raise ELocalModel.Create(Check.Message);
  D := IncludeTrailingPathDelimiter(Dir);
  { lets llama.dll find ggml.dll and the rest beside it }
  SetDllDirectory(PChar(ExcludeTrailingPathDelimiter(Dir)));
  try
    TLlamaApi.Instance.Load(D + 'llama.dll');
    TGgmlApi.Instance.Load(D + 'ggml.dll');
    { only multimodal models need it, and they are not offered }
    if FileExists(D + 'llava_shared.dll') then
      try
        TLlavaApi.Instance.Load(D + 'llava_shared.dll');
      except
      end;
  except
    on E: Exception do
    begin
      if Check.NeedsRuntime then
        raise ELocalModel.Create('Windows could not load the llama.cpp DLLs in ' + Dir +
          ': ' + E.Message + ' They need the Microsoft Visual C++ runtime (the "VC++ 2015-2022 ' +
          'redistributable", x64); install it if it is missing.')
      else
        raise ELocalModel.Create('Windows could not load the llama.cpp DLLs in ' + Dir +
          ': ' + E.Message);
    end;
  end;
  FLibDir := Dir;
  FLogQuiet := Quiet;
  if Quiet and Assigned(TLlamaApi.Instance.llama_log_set) then
    TLlamaApi.Instance.llama_log_set(QuietLlamaLog, nil);
end;

procedure TLlamaLocalEngine.Load(const ModelPath: string; const Opts: TLocalLoadOptions);
var
  Format_: string;
begin
  Unload;
  if not FileExists(ModelPath) then
    raise ELocalModel.Create('The model file is not there: ' + ModelPath);
  LoadLibraries(Opts.DllDir, not Opts.EngineLog);
  Format_ := Opts.ChatFormat;
  { a name the bindings do not have would fail at the first message }
  if (Format_ = '') or
     (TLlamaChatCompletionCollection.Instance.GetChatCompletionHandler(Format_) = nil) then
    Format_ := 'chatml';
  FLlama := TLlama.Create(nil);
  try
    FLlama.ModelPath := ModelPath;
    FLlama.Settings.NCtx := ClampCtx(Opts.NCtx);
    FLlama.Settings.NGpuLayers := Opts.NGpuLayers;
    if Opts.NThreads > 0 then
    begin
      FLlama.Settings.NThreads := Opts.NThreads;
      FLlama.Settings.NThreadsBatch := Opts.NThreads;
    end;
    FLlama.Settings.ChatFormat := Format_;
    FLlama.Settings.Verbose := False;
    FLlama.Init;
  except
    on E: Exception do
    begin
      FreeAndNil(FLlama);
      if E is ELocalModel then raise;
      raise ELocalModel.Create('llama.cpp could not load ' + ExtractFileName(ModelPath) +
        ': ' + E.Message + ' (The DLLs are llama.cpp ' + LOCAL_DLL_LLAMA_BUILD +
        '; a model newer than that, or a damaged file, fails here.)');
    end;
  end;
end;

procedure TLlamaLocalEngine.Unload;
begin
  FreeAndNil(FLlama);
end;

function TLlamaLocalEngine.Loaded: Boolean;
begin
  Result := FLlama <> nil;
end;

function TLlamaLocalEngine.CountTokens(const Text: string): Integer;
begin
  Result := 0;
  if FLlama = nil then Exit;
  try
    Result := Length(FLlama.Tokenize(TEncoding.UTF8.GetBytes(Text), True, True));
  except
    Result := 0;
  end;
end;

function TLlamaLocalEngine.Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
  Temperature: Double; OnPiece: TLocalPieceProc; out Stats: TLocalGenStats): string;
var
  Req: TArray<TChatCompletionRequestMessage>;
  Settings: TLlamaChatCompletionSettings;
  I, Pieces, Prompt: Integer;
  Watch: TStopwatch;
  First: Int64;
  Text: TStringBuilder;
begin
  if FLlama = nil then raise ELocalModel.Create('no model loaded');
  Stats.PromptTokens := 0;
  Stats.ReplyTokens := 0;
  Stats.FirstTokenMs := 0;
  Stats.TotalMs := 0;
  Stats.FinishReason := 'stop';
  SetLength(Req, Length(Msgs));
  Prompt := 0;
  for I := 0 to High(Msgs) do
  begin
    if SameText(Msgs[I].Role, 'system') then
      Req[I] := TChatCompletionRequestMessage.System(Msgs[I].Content)
    else if SameText(Msgs[I].Role, 'assistant') then
      Req[I] := TChatCompletionRequestMessage.Assistant(Msgs[I].Content)
    else
      Req[I] := TChatCompletionRequestMessage.User(Msgs[I].Content);
    { the template's own markers are a handful of tokens a message }
    Prompt := Prompt + CountTokens(Msgs[I].Content) + 4;
  end;
  Settings := TLlamaChatCompletionSettings.Create(Req);
  if Temperature >= 0 then Settings.Temperature := Temperature
  else Settings.Temperature := 0.7;
  if MaxTokens > 0 then Settings.MaxTokens := MaxTokens
  else Settings.MaxTokens := LOCAL_MAX_TOKENS_DEFAULT;
  Settings.Stream := True;
  for I := 0 to High(StopWords) do
    Settings.Stop := Settings.Stop + [StopWords[I]];
  Pieces := 0;
  First := 0;
  Text := TStringBuilder.Create;
  try
    Watch := TStopwatch.StartNew;
    FLlama.CreateChatCompletion(Settings,
      procedure(const AResponse: TChatCompletionStreamResponse; var AContinue: Boolean)
      var
        Chunk: string;
      begin
        if Cancelled then
        begin
          AContinue := False;
          Exit;
        end;
        if Length(AResponse.Choices) = 0 then Exit;
        Chunk := VarToStrDef(AResponse.Choices[0].Delta.Content, '');
        if Chunk = '' then Exit;
        Inc(Pieces);
        if Pieces = 1 then First := Watch.ElapsedMilliseconds;
        Text.Append(Chunk);
        if Assigned(OnPiece) then OnPiece(Chunk);
      end);
    Stats.TotalMs := Watch.ElapsedMilliseconds;
    Result := Text.ToString;
  finally
    Text.Free;
  end;
  Stats.PromptTokens := Prompt;
  Stats.ReplyTokens := Pieces;
  Stats.FirstTokenMs := First;
  if Cancelled then Stats.FinishReason := 'cancelled'
  else if Pieces >= Settings.MaxTokens then Stats.FinishReason := 'length';
end;

{$ELSE}

function LocalEngineSupported: Boolean;
begin
  Result := False;
end;

function CreateLlamaEngine: TLocalEngine;
begin
  Result := nil;
end;

{$ENDIF}

end.
