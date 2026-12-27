unit PasclawChatFiles;
(*
  PasclawChatFiles - the files in Studio's composer before Send, as the
  web chats hold them (chat-attach.js's tray), with no FMX in it so FPC
  builds and tests it (make test-studio-chat-files).

  What is text and what is not, the limits, and the message text are
  PasClaw.Client.Attach's -- chat-attach.js's rules in Pascal, shared with
  the FMX desktop and tested against the JavaScript. This unit is the part
  of the tray that a composer needs on top of them:

    - an item per file, in one of four states: text (inlined into the
      message), uploading (with its percentage), ready (uploaded: its
      workspace path) and error (why: too large, unreadable, the gateway's
      refusal);
    - adding a picked or dropped file (TrayFromFile: inline it, upload it,
      or refuse it -- the same decision the web makes), a pasted text that
      is long enough to be a file (TrayFromText, PasteTextIsFile), and a
      pasted image (saved as a PNG by the caller, then a file);
    - what a chip says (TraySub, TrayHint), the line over the chips
      (TraySummary), whether Send has to wait (TraySendBlock) and the
      message the items make (TrayCompose);
    - the upload itself (TTrayUploader): POST /v1/uploads with the bearer
      token on a thread of its own, its progress and its end handed back
      on the main thread, cancelled when its chip is removed.

  The web sends nothing to the model as an image part: a pasted image is
  uploaded like any other file and the message names its path, so the
  agent's own tools open it. Studio does the same.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, PasClaw.Client.Attach;

const
  { chat-attach.js PASTE_TO_FILE_CHARS: a longer text paste becomes a
    text attachment rather than a wall in the box }
  PasteToFileChars = 1500;
  { the folder a chat with no session yet uploads into (uploads/chat/), as
    the web composers name it }
  TrayNoSession = 'chat';

type
  TTrayState = (atText, atUploading, atReady, atError);

  TTrayItem = record
    Id: Integer;          { unique in the tray, for the upload's answer }
    Name: string;         { shown, and the name it is uploaded under }
    FileName: string;     { the local file an upload reads ('' for text) }
    TempFile: Boolean;    { FileName is Studio's own (a pasted image) }
    Size: Int64;
    State: TTrayState;
    Content: string;      { atText }
    Mime: string;         { the type the message names }
    Path: string;         { atReady: where it landed in the workspace }
    Err: string;          { atError }
    Percent: Integer;     { atUploading }
  end;
  TTrayItems = array of TTrayItem;

  { What Send does with the tray as it is. }
  TTraySend = (traySendNow, traySendWait, traySendRefuse);

(* A picked, dropped or pasted file as an item: inlined text, an upload to
   start (NeedsUpload, State atUploading at 0%), or an error -- too large
   for the upload route, or unreadable. Name '' takes the file's own. *)
function TrayFromFile(Id: Integer; const FileName, Name: string;
  out NeedsUpload: Boolean): TTrayItem;
(* Text as an attachment (a long paste, a Vault entry): cut at the inline
   limit as the web cuts it, with a line saying so. *)
function TrayFromText(Id: Integer; const Name, Content: string): TTrayItem;

function TrayIndexOf(const Items: array of TTrayItem; Id: Integer): Integer;
function TrayBusy(const Items: array of TTrayItem): Boolean;
function TrayFailed(const Items: array of TTrayItem): Boolean;
function TrayUploading(const Items: array of TTrayItem): Integer;

(* Send now (nothing uploading, nothing failed), wait for the uploads to
   finish (the web's ready() awaits them), or refuse while one failed: it
   stays, marked, for the person to remove. *)
function TraySendState(const Items: array of TTrayItem): TTraySend;
{ Why Send did not go, for the status line; '' for traySendNow. }
function TraySendNote(const Items: array of TTrayItem): string;

(* A Send that waits for its uploads belongs to the chat it was pressed in,
   as the web's submit does (it notes activeSessionId and the turns, awaits
   ready(), and sends nothing if another conversation was opened
   meanwhile; the composer stays, with a notice). Gen is the form's chat
   generation (FChatGen), raised by every chat switch; a new chat given its
   id in the meantime is still the same chat. *)
type
  TTrayPending = record
    Armed: Boolean;
    SessionId: string;
    Gen: Integer;
  end;
  TTrayPendingGo = (
    trayPendingHold,      { nothing armed, or still uploading }
    trayPendingSend,      { the uploads are in: Send now }
    trayPendingRefused,   { one failed: not sent, its chip says why }
    trayPendingMoved);    { another chat is open: not sent }

const
  TRAY_MOVED_NOTE = 'Not sent: another conversation was opened while the ' +
    'files were uploading. Press Send to send it here.';

function TrayPendingArm(const SessionId: string; Gen: Integer): TTrayPending;
function TrayPendingNone: TTrayPending;
function TrayPendingNext(const P: TTrayPending; const SessionId: string;
  Gen: Integer; State: TTraySend): TTrayPendingGo;

{ The outgoing message: the attachment blocks, then what was typed. }
function TrayCompose(const Items: array of TTrayItem; const Typed: string): string;

{ A chip's second line: "12 lines · 1.2 KB", "Uploading 40%", "2.1 MB · PNG
  image", or why it failed. }
function TraySub(const It: TTrayItem): string;
{ A chip's hint: its name and size, where it was saved, why it failed. }
function TrayHint(const It: TTrayItem): string;
{ The chip's badge: image, video, audio, pdf, archive, data, code, text or
  file. }
function TrayKind(const It: TTrayItem): string;
{ The line over the chips: "2 attachments: a.txt, b.png", "+N more" past
  three, "uploading 1" while one goes up. }
function TraySummary(const Items: array of TTrayItem): string;

{ The folder name an upload goes under: the chat's id, else "chat". }
function TrayUploadSession(const SessionId: string): string;
{ POST /v1/uploads' address for a file, as the web and the desktop build
  it. }
function TrayUploadPath(const Session, Name: string): string;

{ A text paste long enough to be an attachment rather than typing. }
function PasteTextIsFile(const Text: string): Boolean;
{ "pasted-3.txt", "pasted-3.png". }
function PastedName(N: Integer; const Ext: string): string;

{ An upload's answer, applied to its item. }
procedure TrayUploadDone(var It: TTrayItem; Ok: Boolean; const Path, Err: string);

type
  TTrayProgressEvent = procedure(Id, Percent: Integer) of object;
  TTrayDoneEvent = procedure(Id: Integer; Ok: Boolean; const Path, Err: string) of object;

  TTrayUploader = class;

  { One upload, on its own thread. Freed by its uploader once it ended. }
  TTrayUploadJob = class(TThread)
  private
    FOwner: TTrayUploader;
    FId: Integer;
    FBase, FToken, FSession, FName, FFileName: string;
    FDeleteAfter: Boolean;
    FCancel: Boolean;
    FPercent: Integer;
    FOk: Boolean;
    FPath, FErr: string;
    procedure Progress(Sent, Total: Int64; var Cancel: Boolean);
    procedure SyncProgress;
    procedure SyncDone;
  protected
    procedure Execute; override;
  end;

  (* The tray's uploads: each POST /v1/uploads?session=&name= with the file
     as its body and the bearer token, on a thread, so a large file never
     holds the window. OnProgress and OnDone run on the main thread (through
     TThread.Queue: a GUI's loop, or CheckSynchronize in a console). A
     cancelled upload says nothing: its chip is gone. *)
  TTrayUploader = class
  private
    FJobs: TList;     { running }
    FDead: TList;     { ended, freed at the next chance }
    FOnProgress: TTrayProgressEvent;
    FOnDone: TTrayDoneEvent;
    procedure Reap;
    procedure JobEnded(Job: TTrayUploadJob);
  public
    constructor Create;
    destructor Destroy; override;
    (* Start one. DeleteAfter: FileName is a temporary copy (a pasted
       image), removed once the upload ended either way. *)
    procedure Start(Id: Integer; const Base, Token, Session, Name,
      FileName: string; DeleteAfter: Boolean);
    procedure Cancel(Id: Integer);
    { Cancel every upload whose item is no longer in Ids (its chip was
      removed, the tray was cleared, the chat changed). }
    procedure KeepOnly(const Ids: array of Integer);
    function Running: Integer;
    function IsRunning(Id: Integer): Boolean;
    property OnProgress: TTrayProgressEvent read FOnProgress write FOnProgress;
    property OnDone: TTrayDoneEvent read FOnDone write FOnDone;
  end;

implementation

uses
  PasClaw.Client.Api;

const
{$IFDEF FPC}
  DOT = ' ' + #$C2#$B7 + ' ';            { " · " in UTF-8 }
  TRUNC_MARK = #10 + #$E2#$80#$A6 + '(truncated)';
{$ELSE}
  DOT = ' ' + #$00B7 + ' ';
  TRUNC_MARK = #10 + #$2026 + '(truncated)';
{$ENDIF}

function LinesText(const Content: string): string;
var
  N: Integer;
begin
  N := AttachLineCount(Content);
  if N = 1 then
    Result := '1 line'
  else
    Result := IntToStr(N) + ' lines';
end;

function TrayFromFile(Id: Integer; const FileName, Name: string;
  out NeedsUpload: Boolean): TTrayItem;
var
  Content, Mime: string;
  Size: Int64;
begin
  NeedsUpload := False;
  Result.Id := Id;
  Result.FileName := FileName;
  Result.TempFile := False;
  if Name <> '' then
    Result.Name := Name
  else
    Result.Name := ExtractFileName(FileName);
  Result.Content := '';
  Result.Path := '';
  Result.Err := '';
  Result.Percent := 0;
  Result.Size := 0;
  Result.Mime := '';
  case AttachPrepare(FileName, Content, Mime, Size) of
    ahInline:
      begin
        Result.Size := Size;
        Result.Content := Content;
        Result.Mime := 'text/plain';
        Result.State := atText;
      end;
    ahUpload:
      begin
        Result.Size := Size;
        Result.Mime := Mime;
        { by the name it goes under: a pasted image's temp file says .png
          too, but a file picked as "notes" with no extension is the name }
        if (Name <> '') and (AttachMime(Name) <> 'application/octet-stream') then
          Result.Mime := AttachMime(Name);
        Result.State := atUploading;
        NeedsUpload := True;
      end;
    ahTooLarge:
      begin
        Result.Size := Size;
        Result.Mime := Mime;
        Result.State := atError;
        Result.Err := 'Too large (' + AttachFmtSize(Size) + ') -- the limit is ' +
          AttachFmtSize(AttachUploadMax);
      end;
  else
    Result.State := atError;
    Result.Err := 'Could not read the file';
  end;
end;

function TrayFromText(Id: Integer; const Name, Content: string): TTrayItem;
begin
  Result.Id := Id;
  Result.Name := Name;
  Result.FileName := '';
  Result.TempFile := False;
  Result.Content := Content;
  if AttachTextLength(Result.Content) > AttachInlineMax then
    Result.Content := Copy(Result.Content, 1, AttachInlineMax) + TRUNC_MARK;
  Result.Size := AttachUtf8Size(Result.Content);
  Result.State := atText;
  Result.Mime := 'text/plain';
  Result.Path := '';
  Result.Err := '';
  Result.Percent := 0;
end;

function TrayIndexOf(const Items: array of TTrayItem; Id: Integer): Integer;
var
  I: Integer;
begin
  for I := 0 to High(Items) do
    if Items[I].Id = Id then
      Exit(I);
  Result := -1;
end;

function TrayUploading(const Items: array of TTrayItem): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(Items) do
    if Items[I].State = atUploading then
      Inc(Result);
end;

function TrayBusy(const Items: array of TTrayItem): Boolean;
begin
  Result := TrayUploading(Items) > 0;
end;

function TrayFailed(const Items: array of TTrayItem): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Items) do
    if Items[I].State = atError then
      Exit(True);
  Result := False;
end;

function TraySendState(const Items: array of TTrayItem): TTraySend;
begin
  if TrayFailed(Items) then
    Result := traySendRefuse
  else if TrayBusy(Items) then
    Result := traySendWait
  else
    Result := traySendNow;
end;

function TrayPendingArm(const SessionId: string; Gen: Integer): TTrayPending;
begin
  Result.Armed := True;
  Result.SessionId := SessionId;
  Result.Gen := Gen;
end;

function TrayPendingNone: TTrayPending;
begin
  Result.Armed := False;
  Result.SessionId := '';
  Result.Gen := 0;
end;

function TrayPendingNext(const P: TTrayPending; const SessionId: string;
  Gen: Integer; State: TTraySend): TTrayPendingGo;
begin
  if not P.Armed then
    Exit(trayPendingHold);
  if (Gen <> P.Gen) or ((P.SessionId <> '') and (SessionId <> P.SessionId)) then
    Exit(trayPendingMoved);
  case State of
    traySendNow:
      Result := trayPendingSend;
    traySendRefuse:
      Result := trayPendingRefused;
  else
    Result := trayPendingHold;
  end;
end;

function TraySendNote(const Items: array of TTrayItem): string;
var
  N: Integer;
begin
  case TraySendState(Items) of
    traySendRefuse:
      Result := 'An attachment failed: remove it (or attach it again) to send';
    traySendWait:
      begin
        N := TrayUploading(Items);
        if N = 1 then
          Result := 'Sending once the upload finishes'
        else
          Result := 'Sending once the ' + IntToStr(N) + ' uploads finish';
      end;
  else
    Result := '';
  end;
end;

function TrayCompose(const Items: array of TTrayItem; const Typed: string): string;
var
  Blocks: array of string;
  I, N: Integer;
begin
  SetLength(Blocks, Length(Items));
  N := 0;
  for I := 0 to High(Items) do
    case Items[I].State of
      atText:
        begin
          Blocks[N] := AttachInlineBlock(Items[I].Name, Items[I].Content);
          Inc(N);
        end;
      atReady:
        begin
          Blocks[N] := AttachPathBlock(Items[I].Path, Items[I].Mime, Items[I].Size);
          Inc(N);
        end;
    end;
  SetLength(Blocks, N);
  Result := AttachCompose(Blocks, Typed);
end;

function TraySub(const It: TTrayItem): string;
begin
  case It.State of
    atUploading:
      Result := 'Uploading ' + IntToStr(It.Percent) + '%';
    atError:
      if It.Err <> '' then
        Result := It.Err
      else
        Result := 'Failed';
    atText:
      Result := LinesText(It.Content) + DOT + AttachFmtSize(It.Size);
  else
    Result := AttachFmtSize(It.Size) + DOT + AttachTypeLabel(It.Name, It.Mime);
  end;
end;

function TrayHint(const It: TTrayItem): string;
begin
  Result := It.Name + ' - ' + AttachFmtSize(It.Size);
  if It.Path <> '' then
    Result := Result + #10 + 'Saved as ' + It.Path;
  if It.Err <> '' then
    Result := Result + #10 + It.Err;
end;

function TrayKind(const It: TTrayItem): string;
begin
  Result := AttachKind(It.Name, It.Mime);
  if (It.State = atText) and (Result = 'file') then
    Result := 'text';
end;

function TraySummary(const Items: array of TTrayItem): string;
var
  I, Up: Integer;
  Names: string;
begin
  if Length(Items) = 0 then
    Exit('');
  Names := '';
  for I := 0 to High(Items) do
  begin
    if I > 0 then
      Names := Names + ', ';
    if I >= 3 then
    begin
      Names := Names + '+' + IntToStr(Length(Items) - I) + ' more';
      Break;
    end;
    Names := Names + Items[I].Name;
  end;
  Result := IntToStr(Length(Items)) + ' attachment';
  if Length(Items) <> 1 then
    Result := Result + 's';
  Result := Result + ': ' + Names;
  Up := TrayUploading(Items);
  if Up > 0 then
    Result := Result + ' (uploading ' + IntToStr(Up) + ')';
end;

function TrayUploadSession(const SessionId: string): string;
begin
  if Trim(SessionId) = '' then
    Result := TrayNoSession
  else
    Result := Trim(SessionId);
end;

function UrlEnc(const S: string): string;
const
  HexDigits: array[0..15] of Char = '0123456789ABCDEF';
var
  B: TBytes;
  I: Integer;
  C: Byte;
begin
  { the name's UTF-8 bytes: FPC's string already is them, Delphi's is
    UTF-16 }
{$IFDEF FPC}
  SetLength(B, Length(S));
  for I := 1 to Length(S) do
    B[I - 1] := Ord(S[I]);
{$ELSE}
  B := TEncoding.UTF8.GetBytes(S);
{$ENDIF}
  Result := '';
  for I := 0 to High(B) do
  begin
    C := B[I];
    if ((C >= Ord('A')) and (C <= Ord('Z'))) or ((C >= Ord('a')) and (C <= Ord('z'))) or
       ((C >= Ord('0')) and (C <= Ord('9'))) or (C = Ord('-')) or (C = Ord('_')) or
       (C = Ord('.')) or (C = Ord('~')) then
      Result := Result + Chr(C)
    else
      Result := Result + '%' + HexDigits[C shr 4] + HexDigits[C and 15];
  end;
end;

function TrayUploadPath(const Session, Name: string): string;
begin
  Result := '/v1/uploads?session=' + UrlEnc(Session) + '&name=' + UrlEnc(Name);
end;

function PasteTextIsFile(const Text: string): Boolean;
begin
  Result := AttachTextLength(Text) > PasteToFileChars;
end;

function PastedName(N: Integer; const Ext: string): string;
begin
  Result := 'pasted-' + IntToStr(N) + '.' + Ext;
end;

procedure TrayUploadDone(var It: TTrayItem; Ok: Boolean; const Path, Err: string);
begin
  if Ok then
  begin
    It.State := atReady;
    It.Path := Path;
    It.Err := '';
    It.Percent := 100;
  end
  else
  begin
    It.State := atError;
    if Err <> '' then
      It.Err := 'Upload failed: ' + Err
    else
      It.Err := 'Upload failed';
  end;
end;

{ ---- TTrayUploadJob ---- }

procedure TTrayUploadJob.Progress(Sent, Total: Int64; var Cancel: Boolean);
var
  P: Integer;
begin
  { the job's thread: nothing of the window is touched here }
  if FCancel then
  begin
    Cancel := True;
    Exit;
  end;
  if Total <= 0 then
    Exit;
  P := Integer((Sent * 100) div Total);
  if P > 99 then
    P := 99;        { 100 is the answer, not the last byte }
  if P = FPercent then
    Exit;           { a repaint per percent, not per packet }
  FPercent := P;
  TThread.Queue(nil, SyncProgress);
end;

procedure TTrayUploadJob.SyncProgress;
begin
  if (FOwner <> nil) and not FCancel and Assigned(FOwner.FOnProgress) then
    FOwner.FOnProgress(FId, FPercent);
end;

procedure TTrayUploadJob.SyncDone;
begin
  if FOwner <> nil then
    FOwner.JobEnded(Self);
end;

procedure TTrayUploadJob.Execute;
var
  C: TPasClawClient;
begin
  FOk := False;
  try
    C := TPasClawClient.Create(FBase);
    try
      C.Token := FToken;
      FOk := C.UploadChatFile(FSession, FName, FFileName, Progress, FPath, FErr);
    finally
      C.Free;
    end;
  except
    on E: Exception do
    begin
      FOk := False;
      FErr := E.Message;
    end;
  end;
  if FDeleteAfter then
    DeleteFile(FFileName);
  TThread.Queue(nil, SyncDone);
end;

{ ---- TTrayUploader ---- }

constructor TTrayUploader.Create;
begin
  inherited Create;
  FJobs := TList.Create;
  FDead := TList.Create;
end;

destructor TTrayUploader.Destroy;
var
  I: Integer;
  J: TTrayUploadJob;
begin
  (* Going away with uploads running (the window closing): each is told to
     stop and let go -- not waited for, a stalled connection would hold the
     close for its timeout. Its end, queued, finds no owner. *)
  for I := 0 to FJobs.Count - 1 do
  begin
    J := TTrayUploadJob(FJobs[I]);
    J.FCancel := True;
    J.FOwner := nil;
  end;
  FJobs.Free;
  Reap;
  FDead.Free;
  inherited Destroy;
end;

procedure TTrayUploader.Reap;
var
  I: Integer;
  J: TTrayUploadJob;
begin
  for I := FDead.Count - 1 downto 0 do
  begin
    J := TTrayUploadJob(FDead[I]);
    if J.Finished then
    begin
      J.WaitFor;
      J.Free;
      FDead.Delete(I);
    end;
  end;
end;

procedure TTrayUploader.JobEnded(Job: TTrayUploadJob);
var
  Cancelled: Boolean;
begin
  FJobs.Remove(Job);
  FDead.Add(Job);
  Cancelled := Job.FCancel;
  if (not Cancelled) and Assigned(FOnDone) then
    FOnDone(Job.FId, Job.FOk, Job.FPath, Job.FErr);
end;

procedure TTrayUploader.Start(Id: Integer; const Base, Token, Session, Name,
  FileName: string; DeleteAfter: Boolean);
var
  J: TTrayUploadJob;
begin
  Reap;
  J := TTrayUploadJob.Create(True);
  J.FreeOnTerminate := False;
  J.FOwner := Self;
  J.FId := Id;
  J.FBase := Base;
  J.FToken := Token;
  J.FSession := Session;
  J.FName := Name;
  J.FFileName := FileName;
  J.FDeleteAfter := DeleteAfter;
  J.FPercent := 0;
  FJobs.Add(J);
  J.Start;
end;

procedure TTrayUploader.Cancel(Id: Integer);
var
  I: Integer;
begin
  for I := 0 to FJobs.Count - 1 do
    if TTrayUploadJob(FJobs[I]).FId = Id then
      TTrayUploadJob(FJobs[I]).FCancel := True;
end;

procedure TTrayUploader.KeepOnly(const Ids: array of Integer);
var
  I, K: Integer;
  Keep: Boolean;
  J: TTrayUploadJob;
begin
  for I := 0 to FJobs.Count - 1 do
  begin
    J := TTrayUploadJob(FJobs[I]);
    Keep := False;
    for K := 0 to High(Ids) do
      if Ids[K] = J.FId then
        Keep := True;
    if not Keep then
      J.FCancel := True;
  end;
end;

function TTrayUploader.Running: Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to FJobs.Count - 1 do
    if not TTrayUploadJob(FJobs[I]).FCancel then
      Inc(Result);
end;

function TTrayUploader.IsRunning(Id: Integer): Boolean;
var
  I: Integer;
begin
  for I := 0 to FJobs.Count - 1 do
    if (TTrayUploadJob(FJobs[I]).FId = Id) and not TTrayUploadJob(FJobs[I]).FCancel then
      Exit(True);
  Result := False;
end;

end.
