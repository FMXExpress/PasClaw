(*
  PasClaw.Client.LocalModel.LlamaChat - the text side of talking to a
  llama.cpp model: which way a conversation is written out for it, the
  formats llama.cpp's C API does not render, keeping a model's thinking out
  of the answer, and what of a half-made answer may be shown yet.

  Adapted from Mem.LlamaChat.pas of FMXExpress/Short-Long-Memory-LLM (MIT):
  the Gemma 4 renderer, the "thinking off" rule for the Qwen 3 family and
  gpt-oss, the stripping of a leading <think> block and the UTF-8 hold-back
  come from there. The stop words and the reply filter as a class are
  PasClaw's.

  Nothing here calls llama.cpp, so all of it is tested under Free Pascal on
  Linux (make test-local-engine). The engine is
  PasClaw.Client.LocalModel.Llama.
*)
unit PasClaw.Client.LocalModel.LlamaChat;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.Host;

const
  (* Written out by RenderGemma4 and RenderK2Horizon, not by llama.cpp. *)
  LLAMA_FORMAT_GEMMA4 = 'gemma4';
  LLAMA_FORMAT_K2 = 'k2-horizon';

type
  (* How a reasoning model is kept to its answer, read off its template:
       lrNone     nothing to do;
       lrThink    the Qwen 3 family: a <think> block opens each reply;
       lrHarmony  gpt-oss: an analysis channel, then the final one. *)
  TLlamaReasoning = (lrNone, lrThink, lrHarmony);

(* Is Template one llama.cpp's C API cannot render and this unit can? The
   format's name, or ''. Each is told by its turn marker. *)
function LlamaOwnRenderer(const Template: string): string;
(* Is Name a format this unit writes out (LlamaRender does it)? *)
function LlamaRendersHere(const Name: string): Boolean;
function LlamaRender(const Name: string; const Msgs: TLocalMsgs; AddAssistant: Boolean): string;
function LlamaReasoningOf(const Template: string): TLlamaReasoning;

(* Gemma 4's template, the plain-text path: each message as
   <|turn>role, a line break, the text trimmed, <turn|> and a line break
   (assistant is "model"), then <|turn>model and a line break to open the
   reply. No <bos>: the tokenizer puts it there. Thinking stays off: it
   takes <|think|> in the system turn to switch it on. *)
function RenderGemma4(const Msgs: TLocalMsgs; AddAssistant: Boolean): string;

(* K2-Horizon's template, the plain-text path with thinking off
   (enable_thinking = false): each message as <|ifm|im_start|>role, a line
   break, the text and <|ifm|im_end|>, with nothing between the turns; an
   assistant turn, and the reply being opened, begins with an empty
   <ifm|think> block. No start token: the tokenizer puts it there. *)
function RenderK2Horizon(const Msgs: TLocalMsgs; AddAssistant: Boolean): string;

(* A prompt llama.cpp rendered, with thinking switched off: the reply being
   opened starts on the answer. For lrThink that is an empty
   <think></think> after the opened turn, which is what the Qwen 3.5
   template writes for enable_thinking = false; for lrHarmony, the final
   channel on every assistant turn. *)
function LlamaThinkingOff(const Prompt: string; Kind: TLlamaReasoning;
  AddAssistant: Boolean): string;

(* Text without a leading <think>...</think> block; '' when the block never
   closed (cut off while thinking: no answer). *)
function StripThinking(const Text: string): string;

(* The length of the longest prefix of S that ends on a whole UTF-8
   character: a token can end inside one. *)
function Utf8Whole(const S: UTF8String): Integer;

type
  (* What may be shown of an answer while it is being made.

     Feed it the text as it comes (whole characters). It hands on, through
     OnPiece, only what is settled:
       - a leading <think> block is never shown, nor anything before it is
         known whether one is starting;
       - text that could be the start of a stop word is held until the next
         piece settles it; at a stop word the answer ends (Stopped) and the
         word itself is not part of it;
       - white space at the very start is dropped, and white space at the
         end is held until something follows it.
     Text is exactly what was handed on, so the pieces a listener heard and
     the answer returned are the same. *)
  TLocalReplyFilter = class
  private
    FRaw: string;
    FStart: Integer;       { where the visible answer begins in FRaw; -1 = not known yet }
    FShown: Integer;       { how much of FRaw was handed on }
    FText: string;
    FStopped: Boolean;
    FStops: TLocalStrings;
    FOnPiece: TLocalPieceProc;
    procedure Emit(UpTo: Integer);
    procedure Settle(Final: Boolean);
  public
    constructor Create(const StopWords: TLocalStrings; OnPiece: TLocalPieceProc);
    procedure Feed(const Piece: string);
    (* The answer is complete: hand on what was held back and is text. *)
    procedure Finish;
    property Text: string read FText;
    property Stopped: Boolean read FStopped;
  end;

implementation

const
  THINK_OPEN = '<think>';
  THINK_CLOSE = '</think>';

function IsSpace(C: Char): Boolean;
begin
  Result := CharInSet(C, [#9, #10, #13, ' ']);
end;

function LlamaOwnRenderer(const Template: string): string;
begin
  if Pos('<|turn>', Template) > 0 then
    Result := LLAMA_FORMAT_GEMMA4
  else if Pos('<|ifm|im_start|>', Template) > 0 then
    Result := LLAMA_FORMAT_K2
  else
    Result := '';
end;

function LlamaRendersHere(const Name: string): Boolean;
begin
  Result := (Name = LLAMA_FORMAT_GEMMA4) or (Name = LLAMA_FORMAT_K2);
end;

function LlamaRender(const Name: string; const Msgs: TLocalMsgs; AddAssistant: Boolean): string;
begin
  if Name = LLAMA_FORMAT_GEMMA4 then Result := RenderGemma4(Msgs, AddAssistant)
  else if Name = LLAMA_FORMAT_K2 then Result := RenderK2Horizon(Msgs, AddAssistant)
  else Result := '';
end;

function LlamaReasoningOf(const Template: string): TLlamaReasoning;
begin
  if (Pos('<|im_start|>', Template) > 0) and (Pos(THINK_OPEN, Template) > 0) then
    Result := lrThink
  else if (Pos('<|start|>', Template) > 0) and (Pos('<|channel|>', Template) > 0) then
    Result := lrHarmony
  else
    Result := lrNone;
end;

function RenderGemma4(const Msgs: TLocalMsgs; AddAssistant: Boolean): string;
var
  I: Integer;
  Role: string;
begin
  Result := '';
  for I := 0 to High(Msgs) do
  begin
    Role := LowerCase(Trim(Msgs[I].Role));
    if Role = 'assistant' then Role := 'model'
    else if (Role <> 'system') and (Role <> 'model') then Role := 'user';
    Result := Result + '<|turn>' + Role + #10 + Trim(Msgs[I].Content) + '<turn|>' + #10;
  end;
  if AddAssistant then
    Result := Result + '<|turn>model' + #10;
end;

function RenderK2Horizon(const Msgs: TLocalMsgs; AddAssistant: Boolean): string;
const
  OPEN_ = '<|ifm|im_start|>';
  CLOSE_ = '<|ifm|im_end|>';
  NO_THINKING = '<ifm|think>' + #10 + '</ifm|think>' + #10;
var
  I, P: Integer;
  Role, Text: string;
begin
  Result := '';
  for I := 0 to High(Msgs) do
  begin
    Role := LowerCase(Trim(Msgs[I].Role));
    Text := Msgs[I].Content;
    if Role = 'assistant' then
    begin
      { the template takes the line breaks off the front of an answer }
      P := 1;
      while (P <= Length(Text)) and (Text[P] = #10) do Inc(P);
      Result := Result + OPEN_ + 'assistant' + #10 + NO_THINKING + Copy(Text, P, MaxInt) + CLOSE_;
    end
    else
    begin
      if Role <> 'system' then Role := 'user';
      Result := Result + OPEN_ + Role + #10 + Text + CLOSE_;
    end;
  end;
  if AddAssistant then
    Result := Result + OPEN_ + 'assistant' + #10 + NO_THINKING;
end;

function LlamaThinkingOff(const Prompt: string; Kind: TLlamaReasoning;
  AddAssistant: Boolean): string;
const
  OPENED = '<|im_start|>assistant' + #10;
begin
  Result := Prompt;
  case Kind of
    lrThink:
      { as the Qwen 3.5 template itself writes it with enable_thinking off:
        on the turn being opened only, not on the ones in the history }
      if AddAssistant and (Copy(Result, Length(Result) - Length(OPENED) + 1, Length(OPENED)) = OPENED) then
        Result := Result + THINK_OPEN + #10#10 + THINK_CLOSE + #10#10;
    lrHarmony:
      begin
        Result := StringReplace(Result, '<|start|>assistant<|message|>',
          '<|start|>assistant<|channel|>final<|message|>', [rfReplaceAll]);
        if AddAssistant then
          Result := Result + '<|channel|>final<|message|>';
      end;
  end;
end;

function StripThinking(const Text: string): string;
var
  P: Integer;
begin
  Result := Text;
  if Copy(TrimLeft(Result), 1, Length(THINK_OPEN)) <> THINK_OPEN then Exit;
  P := Pos(THINK_CLOSE, Result);
  if P > 0 then
    Result := TrimLeft(Copy(Result, P + Length(THINK_CLOSE), MaxInt))
  else
    Result := '';
end;

function Utf8Whole(const S: UTF8String): Integer;
var
  I, Need: Integer;
  B: Byte;
begin
  Result := Length(S);
  I := Length(S);
  { back over continuation bytes to the lead byte of the last character }
  while (I > 0) and ((Byte(S[I]) and $C0) = $80) and (Length(S) - I < 3) do
    Dec(I);
  if I = 0 then Exit;
  B := Byte(S[I]);
  if B < $80 then Need := 1
  else if (B and $E0) = $C0 then Need := 2
  else if (B and $F0) = $E0 then Need := 3
  else if (B and $F8) = $F0 then Need := 4
  else Need := 1;
  if Length(S) - I + 1 < Need then
    Result := I - 1;
end;

{ TLocalReplyFilter }

constructor TLocalReplyFilter.Create(const StopWords: TLocalStrings; OnPiece: TLocalPieceProc);
var
  I: Integer;
begin
  inherited Create;
  FStart := -1;
  FOnPiece := OnPiece;
  SetLength(FStops, 0);
  for I := 0 to High(StopWords) do
    if StopWords[I] <> '' then
    begin
      SetLength(FStops, Length(FStops) + 1);
      FStops[High(FStops)] := StopWords[I];
    end;
end;

procedure TLocalReplyFilter.Emit(UpTo: Integer);
var
  Piece: string;
begin
  if UpTo <= FShown then Exit;
  Piece := Copy(FRaw, FShown + 1, UpTo - FShown);
  FShown := UpTo;
  FText := FText + Piece;
  if Assigned(FOnPiece) then FOnPiece(Piece);
end;

procedure TLocalReplyFilter.Settle(Final: Boolean);
var
  I, P, K, Lead, Limit, Hold: Integer;
  Rest: string;
begin
  if FStopped then Exit;
  if FStart < 0 then
  begin
    Lead := 0;
    while (Lead < Length(FRaw)) and IsSpace(FRaw[Lead + 1]) do Inc(Lead);
    Rest := Copy(FRaw, Lead + 1, Length(THINK_OPEN));
    if Rest = THINK_OPEN then
    begin
      P := Pos(THINK_CLOSE, FRaw);
      if P = 0 then Exit;      { still thinking; cut off here, there is no answer }
      FStart := P + Length(THINK_CLOSE) - 1;
    end
    else if (not Final) and (Length(Rest) < Length(THINK_OPEN)) and
       (Copy(THINK_OPEN, 1, Length(Rest)) = Rest) then
      Exit                     { nothing yet, or what could still become <think> }
    else
      FStart := Lead;
    FShown := FStart;
  end;
  if FText = '' then
  begin
    { nothing was shown yet: white space before the answer is not part of it }
    while (FStart < Length(FRaw)) and IsSpace(FRaw[FStart + 1]) do Inc(FStart);
    FShown := FStart;
  end;
  Limit := Length(FRaw);
  { a stop word ends the answer where it begins }
  for I := 0 to High(FStops) do
  begin
    P := Pos(FStops[I], Copy(FRaw, FStart + 1, MaxInt));
    if (P > 0) and (FStart + P - 1 < Limit) then
    begin
      Limit := FStart + P - 1;
      FStopped := True;
    end;
  end;
  if not FStopped and not Final then
  begin
    { the longest tail that is the start of a stop word waits }
    Hold := 0;
    for I := 0 to High(FStops) do
    begin
      K := Length(FStops[I]) - 1;
      if K > Limit - FStart then K := Limit - FStart;
      while K > Hold do
      begin
        if Copy(FRaw, Limit - K + 1, K) = Copy(FStops[I], 1, K) then
        begin
          Hold := K;
          Break;
        end;
        Dec(K);
      end;
    end;
    Dec(Limit, Hold);
  end;
  { white space at the end waits for what follows it, and is dropped if
    nothing does }
  while (Limit > FShown) and IsSpace(FRaw[Limit]) do Dec(Limit);
  Emit(Limit);
end;

procedure TLocalReplyFilter.Feed(const Piece: string);
begin
  if FStopped or (Piece = '') then Exit;
  FRaw := FRaw + Piece;
  Settle(False);
end;

procedure TLocalReplyFilter.Finish;
begin
  Settle(True);
end;

end.
