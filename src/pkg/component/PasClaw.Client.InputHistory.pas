(*
  PasClaw.Client.InputHistory - Up-arrow input history for a native chat
  composer (Studio, the FMX desktop), the web UI's rules in Pascal.

  The web UI's composer (webui.html, userHistory and the keydown after it)
  and the web desktop's (desktop.html, composerHistory) walk back through
  the chat's user turns with Up. A native composer is a multi-line memo,
  so it needs the same three rules, and they are kept here, out of the
  FMX units, where FPC compiles them and lineedit_tests runs them:

    - While NOT navigating, only a single-line draft has its Up taken:
      editing a multi-line draft keeps the memo's own arrows.
    - Once navigating, the arrows move inside a multi-line entry and only
      step history on its first line (Up) or its last line (Down). Up at
      the oldest entry is swallowed and nothing changes.
    - Down past the newest puts back the draft that was in the box. Any
      other key ends navigation (Other).

  The caller says where the caret is and gets told what to do: pass the
  key to the memo, swallow it, or put NewText in the box (caret at its
  end) and swallow it.

  HistoryEntryOf: what a stored user turn contributes -- the typed text,
  without the attached files' blocks (PasClaw.Client.Attach), trimmed.
*)
unit PasClaw.Client.InputHistory;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TComposerHistoryAction = (chaPass, chaSwallow, chaSet);

  TComposerHistory = class
  private
    FIdx: Integer;      { -1: not navigating }
    FDraft: string;
    function GetNavigating: Boolean;
  public
    constructor Create;
    procedure Reset;
    { Up. Entries oldest first. }
    function Up(Entries: TStrings; const Current: string; CaretOnFirstLine: Boolean;
      out NewText: string): TComposerHistoryAction;
    { Down. }
    function Down(Entries: TStrings; CaretOnLastLine: Boolean;
      out NewText: string): TComposerHistoryAction;
    { Any other key: navigation ends; the text stays as it is. }
    procedure Other;
    property Navigating: Boolean read GetNavigating;
  end;

{ The typed text of a user turn, without its attachment blocks; '' when
  there is none. }
function HistoryEntryOf(const UserText: string): string;

implementation

uses
  PasClaw.Client.Attach;

function HistoryEntryOf(const UserText: string): string;
var
  Typed: string;
begin
  AttachParse(UserText, Typed);
  Result := Trim(Typed);
end;

constructor TComposerHistory.Create;
begin
  inherited Create;
  Reset;
end;

procedure TComposerHistory.Reset;
begin
  FIdx := -1;
  FDraft := '';
end;

function TComposerHistory.GetNavigating: Boolean;
begin
  Result := FIdx <> -1;
end;

procedure TComposerHistory.Other;
begin
  FIdx := -1;
end;

function TComposerHistory.Up(Entries: TStrings; const Current: string;
  CaretOnFirstLine: Boolean; out NewText: string): TComposerHistoryAction;
begin
  NewText := '';
  Result := chaPass;
  if (Entries = nil) or (Entries.Count = 0) then Exit;
  if FIdx = -1 then
  begin
    { editing a multi-line draft: leave its arrows alone }
    if (Pos(#10, Current) > 0) or (Pos(#13, Current) > 0) then Exit;
    FDraft := Current;
    FIdx := Entries.Count - 1;
    NewText := Entries[FIdx];
    Exit(chaSet);
  end;
  if not CaretOnFirstLine then Exit;   { move up inside the entry }
  if FIdx > Entries.Count then FIdx := Entries.Count;   { the list shrank }
  if FIdx > 0 then
  begin
    Dec(FIdx);
    NewText := Entries[FIdx];
    Exit(chaSet);
  end;
  Result := chaSwallow;                { at the oldest: stay put }
end;

function TComposerHistory.Down(Entries: TStrings; CaretOnLastLine: Boolean;
  out NewText: string): TComposerHistoryAction;
begin
  NewText := '';
  Result := chaPass;
  if FIdx = -1 then Exit;
  if not CaretOnLastLine then Exit;    { move down inside the entry }
  if (Entries <> nil) and (FIdx < Entries.Count - 1) then
  begin
    Inc(FIdx);
    NewText := Entries[FIdx];
  end
  else
  begin
    FIdx := -1;
    NewText := FDraft;
  end;
  Result := chaSet;
end;

end.
