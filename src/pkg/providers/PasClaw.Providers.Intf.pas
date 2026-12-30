{
  PasClaw.Providers.Intf - the ILLMProvider interface every provider implements.
  Mirrors the LLMProvider interface in pkg/providers/types.go.
}
unit PasClaw.Providers.Intf;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

type
  TStreamCallback = procedure(const Chunk: TStreamChunk) of object;

  ILLMProvider = interface
    ['{6F1E1A1B-7B0E-4B53-B6E3-71D9F1F1A001}']
    function Chat(const Messages: array of TMessage;
                  const Tools:    array of TToolDefinition;
                  const Model:    string;
                  const Options:  TChatOptions): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
    function ChatStream(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
  end;

  { Named alias for `array of ILLMProvider`. Used by TToolLoopConfig.
    Fallbacks and PasClaw.Providers.Factory.ResolveFallbacks. Declared
    here (not in Factory) so PasClaw.Tools.ToolLoop can reference the
    named type without picking up the whole factory dependency, which
    matters under dcc64 -- Delphi 12 enforces strict named-type matching
    on dynamic-array assignments, so an inline `array of ILLMProvider`
    on TToolLoopConfig.Fallbacks would reject the named-type return of
    ResolveFallbacks with E2010. }
  TLLMProviderArray = array of ILLMProvider;

  (* Which config.json provider entry a provider was made from -- its
     "name", which is also what its cached model list is filed under
     (PasClaw.Providers.Models.ModelCachePath). GetName cannot say: two
     vLLM endpoints both answer "vllm". The factory sets it; a provider
     made another way (a test's fake) need not implement it. *)
  IProviderEntry = interface
    ['{6F1E1A1B-7B0E-4B53-B6E3-71D9F1F1A002}']
    function GetEntryName: string;
    procedure SetEntryName(const Name: string);
  end;

  (* Whether a provider can take the pictures a user message carries
     (TMessage.Images). A provider that does not implement IImageInput is
     iisUnknown: the pictures are sent, and a model that cannot read them
     answers with its own error. iisNo is for a provider that has no way
     to carry them at all (the relay): the gateway refuses such a request
     with a 400 before the turn starts. *)
  TImageInputSupport = (iisUnknown, iisNo, iisYes);

  IImageInput = interface
    ['{6F1E1A1B-7B0E-4B53-B6E3-71D9F1F1A003}']
    function ImageInputSupport(const Model: string): TImageInputSupport;
  end;

  (* A provider that takes TChatOptions.CallNote: what changes from call
     to call (the turn's clock, the progress ledger, the working state),
     placed after the request's cached prefix. The tool loop gives such a
     provider the system prompt without those parts and the history
     without the clock, and the note beside them; any other provider gets
     them in the system prompt and the history as before. *)
  ICallNote = interface
    ['{6F1E1A1B-7B0E-4B53-B6E3-71D9F1F1A004}']
    function TakesCallNote: Boolean;
  end;

  { What the built-in providers descend from: carries the entry name. }
  TProviderBase = class(TInterfacedObject, IProviderEntry)
  private
    FEntryName: string;
  public
    function GetEntryName: string;
    procedure SetEntryName(const Name: string);
  end;

(* P's identity for per-provider bookkeeping (the context windows a list
   gave or an overflow taught): its config entry's name when it carries
   one, else GetName; lowercase. '' for nil. *)
function ProviderEntryName(const P: ILLMProvider): string;

{ P takes a call note (ICallNote); False for nil. }
function ProviderTakesCallNote(const P: ILLMProvider): Boolean;

{ P's IImageInput answer for Model; iisUnknown when it has none. }
function ProviderImageSupport(const P: ILLMProvider; const Model: string): TImageInputSupport;

implementation

function ProviderImageSupport(const P: ILLMProvider; const Model: string): TImageInputSupport;
var
  I: IImageInput;
begin
  Result := iisUnknown;
  if (P <> nil) and Supports(P, IImageInput, I) then Result := I.ImageInputSupport(Model);
end;

function ProviderTakesCallNote(const P: ILLMProvider): Boolean;
var
  N: ICallNote;
begin
  Result := (P <> nil) and Supports(P, ICallNote, N) and N.TakesCallNote;
end;

function TProviderBase.GetEntryName: string;
begin
  Result := FEntryName;
end;

procedure TProviderBase.SetEntryName(const Name: string);
begin
  FEntryName := Name;
end;

function ProviderEntryName(const P: ILLMProvider): string;
var
  E: IProviderEntry;
begin
  Result := '';
  if P = nil then Exit;
  if Supports(P, IProviderEntry, E) then Result := E.GetEntryName;
  if Result = '' then Result := P.GetName;
  Result := LowerCase(Trim(Result));
end;

end.
