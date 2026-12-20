program workspace_paths_tests;
(*
  Pins that fs tools resolve RELATIVE paths against the configured workspace
  (CurrentWorkspace) rather than the process's launch directory. Before this,
  a gateway/serve run with sandbox.workspace set still wrote write_file("x")
  into the launch CWD (the repo root), diverging from what the system prompt
  advertised.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Platform,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.FS,
  PasClaw.Tools.WebFetch;

procedure Fail_(const Msg: string);
begin WriteLn('FAIL: ' + Msg); Halt(1); end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin if not Cond then Fail_(Msg); end;

procedure AssertFalse(Cond: Boolean; const Msg: string);
begin if Cond then Fail_(Msg); end;

procedure AssertEqStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")');
end;

var
  Pol: TSandboxPolicy;
  Reg: TToolRegistry;
  WsDir, AbsPath, Err, R: string;
  Port, Tries: Integer;
begin
  WsDir := JoinPath(GetTempDir, 'pcwsrel');
  ForceDirectories(WsDir);
  { fresh }
  if FileExists(JoinPath(WsDir, 'rel.txt')) then DeleteFile(JoinPath(WsDir, 'rel.txt'));
  if FileExists(JoinPath(GetCurrentDir, 'rel.txt')) then DeleteFile(JoinPath(GetCurrentDir, 'rel.txt'));

  Pol := Default(TSandboxPolicy);
  Pol.RestrictToWorkspace := False;   { test resolution, not restriction }
  ConfigureSandbox(Pol, WsDir);

  { ResolveWorkspacePath: relative -> workspace; absolute -> itself. }
  AssertEqStr(ResolveWorkspacePath('rel.txt'),
              ExpandFileName(JoinPath(WsDir, 'rel.txt')),
              'ResolveWorkspacePath resolves relative against the workspace');
  AbsPath := ExpandFileName(JoinPath(WsDir, 'abs.txt'));
  AssertEqStr(ResolveWorkspacePath(AbsPath), AbsPath,
              'ResolveWorkspacePath passes an absolute path through');
  WriteLn('  ok: ResolveWorkspacePath (relative -> workspace, absolute -> itself)');

  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);

    { A relative write must land in the workspace, NOT the launch dir. }
    R := Reg.RunTool('write_file', '{"path":"rel.txt","content":"hi"}', Err);
    AssertEqStr(Err, '', 'write_file relative no error');
    AssertTrue(FileExists(JoinPath(WsDir, 'rel.txt')),
      'relative write_file landed in the workspace');
    AssertFalse(FileExists(JoinPath(GetCurrentDir, 'rel.txt')),
      'relative write_file did NOT land in the launch CWD');

    { A relative read resolves to the same place. }
    AssertEqStr(Reg.RunTool('read_file', '{"path":"rel.txt","plain":true}', Err), 'hi',
      'relative read_file resolves to the workspace');

    { append_file relative resolves too. }
    Reg.RunTool('append_file', '{"path":"rel.txt","content":"!"}', Err);
    AssertEqStr(Reg.RunTool('read_file', '{"path":"rel.txt","plain":true}', Err), 'hi!',
      'relative append_file resolves to the workspace');

    WriteLn('  ok: write/read/append relative paths resolve to the workspace');
  finally
    Reg.Free;
    if FileExists(JoinPath(WsDir, 'rel.txt')) then DeleteFile(JoinPath(WsDir, 'rel.txt'));
    RemoveDir(WsDir);
  end;


  (* web_fetch's save_to resolves like write_file. It was opened as given,
     relative to the process's own directory, so on a gateway the page went
     there, the receipt said "saved to page.html" and read_file -- and a
     PowerShell script in the workspace -- found no such file. *)
  Reg := TToolRegistry.Create;
  try
    RegisterWebFetchTool(Reg);
    RegisterFSTools(Reg, True);
    ForceDirectories(WsDir);
    if FileExists(JoinPath(GetCurrentDir, 'saved.html')) then DeleteFile(JoinPath(GetCurrentDir, 'saved.html'));
    { nothing listens on port 1: the file is opened before the request }
    Reg.RunTool('web_fetch', '{"url":"http://127.0.0.1:1/","save_to":"saved.html"}', Err);
    AssertTrue(FileExists(JoinPath(WsDir, 'saved.html')), 'save_to opened its file in the workspace');
    AssertFalse(FileExists(JoinPath(GetCurrentDir, 'saved.html')), 'not in the launch directory');
    DeleteFile(JoinPath(WsDir, 'saved.html'));
    {$IFDEF UNIX}
    { the whole receipt, from a page a local server hands out }
    if FileSearch('python3', GetEnvironmentVariable('PATH')) <> '' then
    begin
      ForceDirectories(JoinPath(WsDir, 'srv'));
      WriteFileText(JoinPath(JoinPath(WsDir, 'srv'), 'page.html'), '<html><body>hello page</body></html>');
      Port := 20000 + Random(20000);
      RunOneShot(Format('python3 -m http.server %d --bind 127.0.0.1 --directory %s >/dev/null 2>&1 & echo $! > %s',
        [Port, JoinPath(WsDir, 'srv'), JoinPath(WsDir, 'srv.pid')]), '', R);
      try
        R := '';
        for Tries := 1 to 50 do
        begin
          R := Reg.RunTool('web_fetch', Format('{"url":"http://127.0.0.1:%d/page.html","save_to":"got/page.html"}', [Port]), Err);
          if Err = '' then Break;
          Sleep(100);
        end;
        AssertEqStr(Err, '', 'web_fetch saved the page');
        AssertTrue(Pos(ExpandFileName(JoinPath(WsDir, 'got/page.html')), R) > 0,
          'the receipt names the file where it is: ' + R);
        AssertTrue(Pos('read_file', R) > 0, 'and how to read it');
        AssertTrue(Pos('hello page', Reg.RunTool('read_file', '{"path":"got/page.html","plain":true}', Err)) > 0,
          'read_file finds it by the same relative path');
        { a page cut at max_chars says nothing was saved, and how to get it all }
        WriteFileText(JoinPath(JoinPath(WsDir, 'srv'), 'long.html'),
          '<html><body>' + StringOfChar('x', 400) + '</body></html>');
        R := Reg.RunTool('web_fetch', Format('{"url":"http://127.0.0.1:%d/long.html","max_chars":100}', [Port]), Err);
        AssertTrue(Pos('nothing was saved', R) > 0, 'a cut page says nothing was saved: ' + R);
        AssertTrue(Pos('save_to', R) > 0, 'and names save_to');
        DeleteFile(JoinPath(JoinPath(WsDir, 'srv'), 'long.html'));
      finally
        RunOneShot('kill $(cat ' + JoinPath(WsDir, 'srv.pid') + ')', '', R);
        DeleteFile(JoinPath(WsDir, 'srv.pid'));
        DeleteFile(JoinPath(JoinPath(WsDir, 'srv'), 'page.html'));
        RemoveDir(JoinPath(WsDir, 'srv'));
        DeleteFile(JoinPath(JoinPath(WsDir, 'got'), 'page.html'));
        RemoveDir(JoinPath(WsDir, 'got'));
      end;
    end;
    {$ENDIF}
    WriteLn('  ok: web_fetch save_to resolves to the workspace');
  finally
    Reg.Free;
    RemoveDir(WsDir);
  end;

  WriteLn('PASS');
end.
