(*
  PasClaw.Cron.Scheduler - background thread that walks the configured
  cron entries, fires the next-due job, and sleeps until the next deadline.

  Job = invoke a registered skill (Phase 7's PasClaw.Skills) with the
  configured arguments, capture its output, write it to the memory store
  for the cron session, and optionally post to a channel.

  Every tick also checks the nightly maintenance pass (PasClaw.Maintain):
  maintenance.auto runs it once a day at maintenance.at without any cron
  entry, in the active workspace and in any other that had sessions in
  the last day. A cron entry naming "@maintain" takes that workspace's
  schedule over.

  Lifecycle: Start spins up a TThread that loops; RequestStop sets a flag
  and pulses an event so the loop wakes immediately.
*)
unit PasClaw.Cron.Scheduler;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Config,
  PasClaw.Tools.Registry;

type
  { Owned-by-the-scheduler-thread copy of the cron entries, so the model's
    cron tool can edit config.json and have new jobs picked up live without
    any cross-thread mutation of the shared TConfig (which the gateway's
    /v1/cron handler also reads). See ReloadCronsIfChanged. }
  TCronEntryArray = array of TCronEntry;

  { The scheduler's clock. nil is Now; tests set one. }
  TCronClock = function: TDateTime;

  TCronScheduler = class
  private
    FCfg:      TConfig;
    FRegistry: TToolRegistry;
    FThread:   TThread;
    FStopEvt:  TEvent;
    FStop:     Boolean;
    FState:    TObject;   { TCronState -- opaque to avoid uses-cycle at decl time }
    FCrons:      TCronEntryArray;  { private copy RunOnce iterates }
    FCronsPath:  string;           { config.json path we watch }
    FCronsMtime: TDateTime;        { last-seen config mtime; 0 = unknown }
    { maintenance.auto / maintenance.at, re-read with the crons so a
      settings change applies without a restart. }
    FAutoMaintain: Boolean;
    FMaintainAt:   string;
    FNightly:      Boolean;        { this process runs the nightly pass }
    FBadAtLogged:  string;         { the bad "at" already warned about }
    FSkipLogged:   TStringList;    { "date|workspace" skip lines already logged }
    FClock:        TCronClock;
    FProfile:      string;
    procedure ReloadCronsIfChanged;
    procedure RunAutoMaintenance(const Now_: TDateTime);
  public
    constructor Create(Cfg: TConfig; Registry: TToolRegistry);
    destructor  Destroy; override;
    procedure Start;
    procedure RequestStop;
    procedure WaitForStop;
    { One tick: fire the due cron entries, then the nightly pass when it
      is due. The thread calls it every ~30 s; tests call it directly. }
    procedure RunOnce;
    property Clock: TCronClock read FClock write FClock;
    { Whether this scheduler runs the nightly maintenance pass (when
      maintenance.auto is on). The gateway's does; `serve`'s does not, so
      one home with both running gets one pass. }
    property NightlyMaintenance: Boolean read FNightly write FNightly;
    { The profile the owning process booted under (`--profile`, or what
      the environment and config.json resolved to then). Every config the
      scheduler re-reads -- the crons and maintenance settings after a
      change, the nightly pass's own -- is loaded under it, so the pass
      runs with the settings the gateway runs with. '' = none. }
    property Profile: string read FProfile write FProfile;
  end;

implementation

uses
  PasClaw.Workspaces,
  DateUtils,
  PasClaw.Logger,
  PasClaw.Cron.Expr,
  PasClaw.Cron.State,
  PasClaw.Cron.Sinks,
  PasClaw.Maintain,
  PasClaw.Memory.Provision,   { the local search models, fetched in the background }
  PasClaw.Utils,
  PasClaw.Skills.Loader;

type
  TCronThread = class(TThread)
  private
    FOwner: TCronScheduler;
  protected
    procedure Execute; override;
  public
    constructor Create(Owner: TCronScheduler);
  end;

constructor TCronThread.Create(Owner: TCronScheduler);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FOwner := Owner;
end;

procedure TCronThread.Execute;
begin
  while not Terminated do
  begin
    try
      FOwner.RunOnce;
    except
      on E: Exception do
        LogError('cron: scheduler loop error: %s', [E.Message]);
    end;
    { Sleep ~30s between ticks; 1-minute cron granularity tolerates this. }
    if FOwner.FStopEvt.WaitFor(30000) = wrSignaled then Break;
    if FOwner.FStop then Break;
  end;
end;

(* ---- TCronScheduler ---- *)

{ Element-wise copy into the named TCronEntryArray. dcc64 (Delphi 12) won't
  assign Copy(Cfg.Crons) -- an anonymous `array of TCronEntry` -- to the
  named type (E2010 strict named-type matching; FPC is lenient). An open-
  array param accepts either shape, and per-element record assignment is
  always compatible. }
procedure CopyCronEntries(const Src: array of TCronEntry; out Dst: TCronEntryArray);
var
  i: Integer;
begin
  SetLength(Dst, Length(Src));
  for i := 0 to High(Src) do
    Dst[i] := Src[i];
end;

constructor TCronScheduler.Create(Cfg: TConfig; Registry: TToolRegistry);
var
  State: TCronState;
begin
  inherited Create;
  FCfg      := Cfg;
  FRegistry := Registry;
  FStopEvt  := TEvent.Create(nil, True, False, '');
  State := TCronState.Create(DefaultCronStatePath);
  State.Load;
  FState := State;
  { Seed our private entry list from the startup config, and remember the
    config file's mtime so ReloadCronsIfChanged can pick up later edits
    (the model's cron tool writes config.json). }
  CopyCronEntries(Cfg.Crons, FCrons);
  FAutoMaintain := Cfg.Maintenance.Auto;
  FMaintainAt   := Cfg.Maintenance.At;
  FSkipLogged   := TStringList.Create;
  FCronsPath  := GetConfigPath;
  FCronsMtime := 0;
  FileAge(FCronsPath, FCronsMtime);
end;

function IfThenWs(const Ws: string): string;
begin
  if Ws = '' then Result := '' else Result := ' workspace=' + Ws;
end;

procedure TCronScheduler.ReloadCronsIfChanged;
{ Cheap mtime poll: when config.json changed since we last loaded it,
  re-read and replace our private FCrons. Runs only on the scheduler
  thread, so FCrons is never touched concurrently -- no lock needed, and
  we never mutate the shared FCfg the gateway also reads. }
var
  Mtime: TDateTime;
  Fresh: TConfig;
begin
  if FCronsPath = '' then Exit;
  Mtime := 0;
  if not FileAge(FCronsPath, Mtime) then Exit;   { file gone -- keep current }
  if (FCronsMtime <> 0) and (Mtime <= FCronsMtime) then Exit;
  Fresh := LoadConfig(FProfile);
  try
    CopyCronEntries(Fresh.Crons, FCrons);
    FAutoMaintain := Fresh.Maintenance.Auto;
    FMaintainAt   := Fresh.Maintenance.At;
    FCronsMtime := Mtime;
    LogInfo('cron: reloaded %d entr(ies) after config change', [Length(FCrons)]);
  finally
    Fresh.Free;
  end;
end;

destructor TCronScheduler.Destroy;
begin
  RequestStop;
  WaitForStop;
  FStopEvt.Free;
  FState.Free;
  FSkipLogged.Free;
  inherited Destroy;
end;

procedure TCronScheduler.Start;
begin
  if FThread <> nil then Exit;
  FThread := TCronThread.Create(Self);
  FThread.Start;
  LogInfo('cron: scheduler started (%d entries)', [Length(FCfg.Crons)]);
end;

procedure TCronScheduler.RequestStop;
begin
  FStop := True;
  FStopEvt.SetEvent;
end;

procedure TCronScheduler.WaitForStop;
begin
  if FThread <> nil then
  begin
    FThread.WaitFor;
    FreeAndNil(FThread);
  end;
end;

procedure TCronScheduler.RunOnce;
var
  i: Integer;
  Expr: TCronExpr;
  Next, Now_, LookFrom: TDateTime;
  LastFired: Int64;
  ShouldFire, Dirty: Boolean;
  Output, Err: string;
  Entry: TCronEntry;
  State: TCronState;
begin
  if Assigned(FClock) then Now_ := FClock() else Now_ := Now;
  State := TCronState(FState);
  Dirty := False;

  { Pick up any config.json edits (e.g. the model's cron tool) before the
    sweep, so new jobs go live within one tick instead of needing a restart. }
  ReloadCronsIfChanged;

  for i := 0 to High(FCrons) do
  begin
    Entry := FCrons[i];
    if not Entry.Enabled then Continue;
    if not ParseCronExpr(Entry.Spec, Expr) then
    begin
      LogWarn('cron[%s]: invalid expression %s', [Entry.Id, Entry.Spec]);
      Continue;
    end;

    { Compute the next fire time AFTER the last successful run. If
      this cron has never fired, anchor the search on (Now - 60s) so a
      newly-added entry doesn't backfire for every minute of history.
      If a fire was missed (downtime, restart, sleep), NextFireAfter
      returns the earliest missed slot -- we fire exactly once, then
      catch up on the next tick. }
    LastFired := State.GetLastFired(Entry.Id);
    if LastFired > 0 then
      LookFrom := UnixToDateTime(LastFired)
    else
      LookFrom := IncSecond(Now_, -60);

    Next := NextFireAfter(Expr, LookFrom);
    ShouldFire := (Next > 0) and (Next <= Now_);
    if not ShouldFire then Continue;

    LogInfo('cron[%s]: firing skill=%s args=%s%s',
            [Entry.Id, Entry.Skill, Entry.Args,
             IfThenWs(Entry.Workspace)]);
    (* A tagged job fires AS its workspace: memory, sessions, notes and
       skills all resolve there for the duration, via the thread pin --
       process-global state would race with concurrent requests. Untagged
       entries keep the old behaviour (whatever workspace is active). *)
    if Entry.Workspace <> '' then
      SetThreadWorkspace(Entry.Workspace);
    try
      (* The one reserved skill name. "@maintain" is not a skill on disk
         but the nightly maintenance pass (PasClaw.Maintain), run here in
         the scheduler so operators get "my agent gets better over time"
         from one cron line instead of a shell skill that shells out to
         the binary that is already running. *)
      if SameText(Entry.Skill, MaintenanceCronSkill) then
        Output := RunMaintenanceForCron(FCfg, Err)
      else if FRegistry = nil then
        { A gateway started with --no-tools has no skills to run; it still
          runs a scheduler, for the maintenance pass. }
        Err := 'not run: this process has no tools (--no-tools), so only ' +
               MaintenanceCronSkill + ' runs from the schedule'
      else
        Output := RunSkill(FRegistry, Entry.Skill, Entry.Args, Err);
    finally
      if Entry.Workspace <> '' then
        SetThreadWorkspace('');
    end;

    if Err <> '' then
      LogWarn('cron[%s]: skill error: %s', [Entry.Id, Err])
    else
    begin
      if Output <> '' then
        LogInfo('cron[%s]: %s', [Entry.Id, Copy(Output, 1, 200)]);
      AppendCronToDaily(Entry.Id, Entry.Skill, Output);
      if Entry.ChannelKind <> '' then
        PostCronToChannel(Entry.ChannelKind, Entry.ChannelTarget,
          Format('cron[%s] (%s):'#10'%s', [Entry.Id, Entry.Skill, Output]));
    end;

    { Stamp the SLOT we just handled, not Now. Subsequent ticks then
      compute NextFireAfter(slot) which returns the NEXT missed slot
      (or future slot if caught up), so a long downtime catches up
      one slot per tick instead of skipping the rest. Stamp regardless
      of skill success -- a permanently-failing job would otherwise
      retry the same slot on every tick forever; fix the skill and the
      next due slot fires. }
    State.SetLastFired(Entry.Id, DateTimeToUnix(Next));
    Dirty := True;
  end;

  if Dirty then State.Save;

  RunAutoMaintenance(Now_);

  { The local search models: once a day until they are all on disk. }
  if FCfg <> nil then
  try
    MaybeAutoProvision(GetHome, FCfg.MemoryAutoProvision, FCfg.VectorSearchEnabled,
                       FCfg.RerankSearchEnabled, FCfg.RerankModel,
                       FormatDateTime('yyyy-mm-dd', Now_));
  except
    on E: Exception do
      LogWarn('memory: automatic fetch of the search models failed to start: %s',
              [E.Message]);
  end;
end;

{ True when an enabled cron entry runs "@maintain" in workspace Ws: one
  tagged with it, or an untagged one while Ws is the active workspace
  (an untagged entry fires in whatever workspace is active). }
function CronRunsMaintenance(const Crons: TCronEntryArray; const Ws, Active: string): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(Crons) do
    if Crons[i].Enabled and SameText(Crons[i].Skill, MaintenanceCronSkill) and
       ((Crons[i].Workspace = Ws) or ((Crons[i].Workspace = '') and (Ws = Active))) then
      Exit(True);
  Result := False;
end;

{ Whether any saved session in WsRoot changed after Since. }
function SessionsChangedSince(const WsRoot: string; Since: TDateTime): Boolean;
var
  Rec: TSearchRec;
  Dir: string;
begin
  Result := False;
  Dir := JoinPath(WsRoot, 'sessions');
  if FindFirst(JoinPath(Dir, '*.json'), faAnyFile, Rec) <> 0 then Exit;
  try
    repeat
      if ((Rec.Attr and faDirectory) = 0) and (FileDateToDateTime(Rec.Time) > Since) then
        Exit(True);
    until FindNext(Rec) <> 0;
  finally
    FindClose(Rec);
  end;
end;

procedure TCronScheduler.RunAutoMaintenance(const Now_: TDateTime);
var
  AtMin, i: Integer;
  Today, Active, Last, Output, Err, Key: string;
  Ws: TWorkspaceInfoArray;
  Cfg: TConfig;
begin
  if not (FNightly and FAutoMaintain) then Exit;
  if not ParseMaintainAt(FMaintainAt, AtMin) then
  begin
    if FBadAtLogged <> FMaintainAt then
    begin
      LogWarn('maintain: maintenance.at "%s" is not HH:MM; using %s',
              [FMaintainAt, DefaultMaintenanceAt]);
      FBadAtLogged := FMaintainAt;
    end;
    ParseMaintainAt(DefaultMaintenanceAt, AtMin);
  end;
  { Before the hour nothing is due anywhere: skip the directory walk. }
  if MinuteOfTheDay(Now_) < AtMin then Exit;

  Today  := FormatDateTime('yyyy-mm-dd', Now_);
  Active := ActiveWorkspaceName;
  Ws := ListWorkspaces;
  for i := 0 to High(Ws) do
  begin
    if not DirectoryExists(Ws[i].Path) then Continue;
    { The active workspace every night; another only after a day with
      sessions in it, so an idle desktop does not collect a report a day. }
    if (Ws[i].Name <> Active) and not SessionsChangedSince(Ws[i].Path, IncDay(Now_, -1)) then
      Continue;
    Last := LastMaintenanceDate(Ws[i].Path, Today);
    if not ShouldAutoMaintain(Now_, AtMin, Last, CronRunsMaintenance(FCrons, Ws[i].Name, Active), True) then
    begin
      Key := Today + '|' + Ws[i].Name;
      if (Last >= Today) and (FSkipLogged.IndexOf(Key) < 0) then
      begin
        LogInfo('maintain: %s already had its pass today; next after %s tomorrow',
                [Ws[i].Name, FMaintainAt]);
        FSkipLogged.Add(Key);
      end;
      Continue;
    end;

    { Claim the day first: a pass that fails is not retried every tick. }
    StampMaintenance(Ws[i].Path, Today);
    LogInfo('maintain: nightly pass for %s (maintenance.at %s)', [Ws[i].Name, FMaintainAt]);
    SetThreadWorkspace(Ws[i].Name);
    try
      Cfg := LoadConfig(FProfile);
      try
        Output := RunMaintenanceForCron(Cfg, Err, Now_);
      finally
        Cfg.Free;
      end;
    finally
      SetThreadWorkspace('');
    end;
    if Err <> '' then
      LogWarn('maintain: nightly pass for %s failed: %s', [Ws[i].Name, Err])
    else
      LogInfo('maintain: %s', [Output]);
  end;
end;

end.
