(*
  PasClaw.Client.Suggest - the next-prompt guess in a native chat composer
  (Studio, the FMX desktop), the web UI's rules in Pascal.

  When a turn ends well and the composer is empty, the web UI asks the
  gateway for a guess at the person's next message (POST /v1/suggest,
  docs/gateway.md) and shows it grey in the empty box (webui.html,
  suggestFetch; desktop.html, composerSuggest). A native composer keeps the
  same rules, and they are kept here, out of the FMX units, where FPC
  compiles them and suggest_clients_tests runs them:

    - Only the latest fetch counts, and only for the chat still open, the
      box still empty and no turn running (Start / Arrive).
    - Tab, or Right in the empty box, takes it: the caller puts Take's text
      in the box and tells the gateway "taken". Up hides it and stays
      history's key. Enter is not a key here: the box is empty, so Enter
      sends nothing (Key).
    - Typing hides it, as "not taken" when one was on show; a new turn or
      another chat hides it without a word (Changed / Hide).

  The caller draws it -- as the memo's TextPrompt, which shows only while
  the box is empty -- and makes the HTTP calls off the UI thread.
  ParseSuggestReply reads the route's answer; SuggestEnabledInConfig reads
  prompt_suggestions.enabled from a GET /v1/config body.
*)
unit PasClaw.Client.Suggest;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils;

const
  { the key codes Key takes: FMX's vkTab / vkRight / vkUp }
  SuggestKeyTab   = 9;
  SuggestKeyRight = 39;
  SuggestKeyUp    = 38;

type
  TSuggestKeyAction = (skaPass, skaAccept, skaHide);

  TComposerSuggest = class
  private
    FText: string;
    FSession: string;
    FSeq: Integer;
    FFetching: Boolean;
    function GetShowing: Boolean;
  public
    (* A fetch for Session begins (a turn of the open chat ended well):
       whatever was shown goes, not counted. Returns the fetch's ticket. *)
    function Start(const Session: string): Integer;
    (* A fetch's answer. True: show Text now (Text / Session are set).
       False -- and nothing shown -- when it is not the latest fetch, it has
       no text, or the chat it was for is no longer OpenSession, the box is
       not empty or a turn is running (Busy). *)
    function Arrive(Ticket: Integer; const Session, AText, OpenSession: string;
      BoxEmpty, Busy: Boolean): Boolean;
    (* Hide it and abandon a fetch in flight. Ignored: it was typed over,
       so FeedbackSession is the session to tell "not taken" ('' when
       nothing was on show, or not Ignored). *)
    procedure Hide(Ignored: Boolean; out FeedbackSession: string); overload;
    procedure Hide; overload;
    (* The box now holds Box (a change the caller did not make itself).
       Non-empty with a guess on show or a fetch running: hidden, as typed
       over. True when something was hidden. *)
    function Changed(const Box: string; out FeedbackSession: string): Boolean;
    (* A key in the composer; Modifiers = Shift, Ctrl, Alt or Command held.
       skaAccept: Tab, or Right, with a guess on show and the box empty --
       call Take and swallow the key. skaHide: Up over a guess -- it is
       hidden (nothing to tell), the key goes on to the history. *)
    function Key(KeyCode: Word; const Box: string; Modifiers: Boolean): TSuggestKeyAction;
    (* Take the guess: its text for the box, and the session to tell
       "taken". Hidden afterwards. *)
    function Take(out Session: string): string;
    property Text: string read FText;
    property Session: string read FSession;
    property Showing: Boolean read GetShowing;
    property Fetching: Boolean read FFetching;
  end;

(* /v1/suggest's answer: the guess ('' when none), and when there is none
   why ("skipped", else "no suggestion"). *)
function ParseSuggestReply(const Body: string; out Skipped: string): string;

{ prompt_suggestions.enabled in a config body (GET /v1/config); True when
  it is not there, or the body does not parse, as the gateway's default. }
function SuggestEnabledInConfig(const ConfigJSON: string): Boolean;

implementation

uses
  PasClaw.JSON;

var
  (* Tickets count for the whole process, not per object: a composer
     closed and opened again gets a new TComposerSuggest, and a per-object
     count would hand its first fetch ticket 1 again -- so an answer still
     on its way to the old one would pass for the new one's (Codex review
     on #827). *)
  GSuggestSeq: Integer = 0;

function NextSuggestTicket: Integer;
begin
  {$IFDEF FPC}
  Result := InterLockedIncrement(GSuggestSeq);
  {$ELSE}
  Result := AtomicIncrement(GSuggestSeq);
  {$ENDIF}
end;


function TComposerSuggest.GetShowing: Boolean;
begin
  Result := FText <> '';
end;

function TComposerSuggest.Start(const Session: string): Integer;
begin
  Hide;
  FSeq := NextSuggestTicket;
  FFetching := True;
  Result := FSeq;
end;

function TComposerSuggest.Arrive(Ticket: Integer; const Session, AText,
  OpenSession: string; BoxEmpty, Busy: Boolean): Boolean;
begin
  Result := False;
  if (Ticket <> FSeq) or not FFetching then Exit;   { hidden, or another fetch, meanwhile }
  FFetching := False;
  if (Trim(AText) = '') or (Session = '') or (Session <> OpenSession) or
     not BoxEmpty or Busy then
    Exit;
  FText := Trim(AText);
  FSession := Session;
  Result := True;
end;

procedure TComposerSuggest.Hide(Ignored: Boolean; out FeedbackSession: string);
begin
  FeedbackSession := '';
  if Ignored and (FText <> '') then FeedbackSession := FSession;
  if FFetching then
  begin
    FFetching := False;
    FSeq := NextSuggestTicket;
  end;
  FText := '';
  FSession := '';
end;

procedure TComposerSuggest.Hide;
var
  Dummy: string;
begin
  Hide(False, Dummy);
end;

function TComposerSuggest.Changed(const Box: string; out FeedbackSession: string): Boolean;
begin
  FeedbackSession := '';
  Result := (Box <> '') and ((FText <> '') or FFetching);
  if Result then Hide(True, FeedbackSession);
end;

function TComposerSuggest.Key(KeyCode: Word; const Box: string;
  Modifiers: Boolean): TSuggestKeyAction;
begin
  Result := skaPass;
  if (FText = '') or (Box <> '') or Modifiers then Exit;
  if (KeyCode = SuggestKeyTab) or (KeyCode = SuggestKeyRight) then
    Result := skaAccept
  else if KeyCode = SuggestKeyUp then
  begin
    Hide;
    Result := skaHide;
  end;
end;

function TComposerSuggest.Take(out Session: string): string;
begin
  Result := FText;
  Session := FSession;
  Hide;
end;

function ParseSuggestReply(const Body: string; out Skipped: string): string;
begin
  Skipped := '';
  Result := Trim(JsonReadStr(Body, 'suggestion', ''));
  if Result = '' then
  begin
    Skipped := JsonReadStr(Body, 'skipped', '');
    if Skipped = '' then Skipped := 'no suggestion';
  end;
end;

function SuggestEnabledInConfig(const ConfigJSON: string): Boolean;
var
  Root, Obj: TJsonObject;
begin
  Result := True;
  try
    Root := TJsonObject.Parse(ConfigJSON);
  except
    Root := nil;
  end;
  if Root = nil then Exit;
  try
    Obj := Root.ChildObject('prompt_suggestions');
    if Obj <> nil then
    try
      Result := Obj.GetBool('enabled', True);
    finally
      Obj.Free;
    end;
  finally
    Root.Free;
  end;
end;

end.
