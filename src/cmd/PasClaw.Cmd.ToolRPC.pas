(*
  PasClaw.Cmd.ToolRPC -- the `pasclaw __tool` subcommand.

  Internal subcommand the spawned execute_code script uses to call
  back into the parent PasClaw process's tool registry. Reads the
  port + token from $PASCLAW_HOME/run/tool-rpc.json, opens a TCP
  connection to that port, sends one JSON-line request, prints
  the response on stdout, exits with the appropriate code.

  Usage from inside an execute_code script:

      pasclaw __tool memory_search '{"q":"sandbox enforcement"}'
      pasclaw __tool fs_read       '{"path":"src/main.go"}'

  The arguments can also come from elsewhere, where a shell makes the
  JSON hard to pass (Windows PowerShell 5.1 drops the quotes inside an
  argument it hands a program):

      pasclaw __tool fs_read @args.json            a file (UTF-8, or UTF-16 with a BOM)
      pasclaw __tool fs_read --args-file args.json the same
      pasclaw __tool fs_read --args-stdin          standard input (the
                                                   PowerShell `tool` helper)

  The double-underscore prefix keeps this off the operator-facing
  help list -- it's a callback channel, not a UI surface. Operators
  CAN run it from a regular shell to debug the RPC server, but
  there's no reason to advertise it.

  Exit codes:
    0   tool ran cleanly; result printed to stdout
    1   tool returned a non-empty error; err message printed to stderr
    2   RPC discovery / connection / protocol failure; message on stderr
*)
unit PasClaw.Cmd.ToolRPC;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

function Cmd_ToolRPC_Run(const Argv: array of string): Integer;

implementation

uses
  {$IFDEF MSWINDOWS}Windows,{$ENDIF}
  SysUtils, Classes,
  IdTCPClient, IdGlobal,
  PasClaw.CliUI,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Tools.RPC;

const
  { what an argument that is not JSON gets told }
  ArgsHint = ' -- pass the JSON in a file instead (`__tool <name> @args.json`; ''@args.json'' in PowerShell) ' +
             'or on standard input (`__tool <name> --args-stdin`)';

function PrintErr_(const S: string): Integer;
begin
  WriteLn(ErrOutput, S);
  Result := 2;
end;

{ A file of arguments as text: UTF-16 when it starts with a byte order
  mark (Windows PowerShell 5.1's `>` and Out-File write that), else
  ReadFileText's UTF-8 with its fallbacks. }
function ReadArgsFile(const Path: string; out Text, ErrMsg: string): Boolean;
var
  F: TFileStream;
  B: TBytes;
begin
  Result := False;
  Text := '';
  ErrMsg := '';
  if (Path = '') or not FileExists(NormalizePathSep(Path)) then
  begin
    ErrMsg := '__tool: no arguments file "' + Path + '"';
    Exit;
  end;
  try
    F := TFileStream.Create(NormalizePathSep(Path), fmOpenRead or fmShareDenyWrite);
    try
      SetLength(B, F.Size);
      if Length(B) > 0 then F.ReadBuffer(B[0], Length(B));
    finally
      F.Free;
    end;
  except
    on E: Exception do
    begin
      ErrMsg := '__tool: cannot read "' + Path + '": ' + E.Message;
      Exit;
    end;
  end;
  if (Length(B) >= 2) and (B[0] = $FF) and (B[1] = $FE) then
    {$IFDEF FPC}
    Text := string(UTF8Encode(TEncoding.Unicode.GetString(B, 2, Length(B) - 2)))
    {$ELSE}
    Text := TEncoding.Unicode.GetString(B, 2, Length(B) - 2)
    {$ENDIF}
  else if (Length(B) >= 2) and (B[0] = $FE) and (B[1] = $FF) then
    {$IFDEF FPC}
    Text := string(UTF8Encode(TEncoding.BigEndianUnicode.GetString(B, 2, Length(B) - 2)))
    {$ELSE}
    Text := TEncoding.BigEndianUnicode.GetString(B, 2, Length(B) - 2)
    {$ENDIF}
  else
    Text := ReadFileText(Path);
  Result := True;
end;

{ The tool's arguments from standard input: the PowerShell `tool` helper
  pipes them (`--args-stdin`). }
function ReadArgsFromStdin: string;
var
  Stream: THandleStream;
  Bytes: TBytesStream;
  Buffer: array[0..4095] of Byte;
  Count, Start: Integer;
begin
  {$IFDEF MSWINDOWS}
  { The process's standard input as Windows hands it over. Under Wine,
    TTextRec(Input).Handle read nothing from a pipe or a redirected
    file, and the call went out with empty arguments. }
  Stream := THandleStream.Create(GetStdHandle(STD_INPUT_HANDLE));
  {$ELSE}
  Stream := THandleStream.Create(TTextRec(Input).Handle);
  {$ENDIF}
  try
    Bytes := TBytesStream.Create(nil);
    try
      repeat
        Count := Stream.Read(Buffer, SizeOf(Buffer));
        if Count < 0 then
        begin
          {$IFDEF MSWINDOWS}
          { PowerShell closed the write end after sending the JSON. }
          if GetLastError = ERROR_BROKEN_PIPE then Break;
          {$ENDIF}
          raise EReadError.Create('failed to read tool arguments');
        end;
        if Count > 0 then Bytes.WriteBuffer(Buffer, Count);
      until Count = 0;
      { A byte order mark is skipped: the JSON parser refuses it. }
      Start := 0;
      if (Bytes.Size >= 3) and (Bytes.Bytes[0] = $EF) and (Bytes.Bytes[1] = $BB) and
         (Bytes.Bytes[2] = $BF) then
        Start := 3;
      Result := TEncoding.UTF8.GetString(Bytes.Bytes, Start, Bytes.Size - Start);
    finally
      Bytes.Free;
    end;
  finally
    Stream.Free;
  end;
end;

function Cmd_ToolRPC_Run(const Argv: array of string): Integer;
var
  ToolName, ArgsJSON, Spec, Token, Host, Err, Response, ResultText, RespErr, CatalogServer: string;
  Catalog: Boolean;
  Port: Integer;
  Client: TIdTCPClient;
  Req, Resp, ArgsObj: TJsonObject;
begin
  {$IFDEF FPC}
  { The result is UTF-8 and goes out as it is: under LC_ALL=C the RTL
    converted it to the locale's ASCII on the way to stdout, and every
    character outside it became "?". }
  SetTextCodePage(Output, CP_UTF8);
  SetTextCodePage(ErrOutput, CP_UTF8);
  {$ENDIF}
  if Length(Argv) < 1 then
    Exit(PrintErr_('Usage: pasclaw __tool <name> [args-json] | pasclaw __tool --catalog [server]'));

  ToolName := Argv[0];
  Catalog := (ToolName = '--catalog');
  if Catalog then
  begin
    if Length(Argv) >= 2 then CatalogServer := Argv[1] else CatalogServer := '';
    ArgsJSON := '{}';
  end
  else
  begin
    { Spec apart from ArgsJSON: an out parameter is cleared before the
      call reads its other arguments, so ReadArgsFile(Copy(ArgsJSON..),
      ArgsJSON) would read the path from an empty string. }
    if Length(Argv) >= 2 then
      Spec := Argv[1]
    else
      Spec := '{}';
    if Spec = '--args-stdin' then
      ArgsJSON := ReadArgsFromStdin
    else if Spec = '--args-file' then
    begin
      if Length(Argv) < 3 then
        Exit(PrintErr_('__tool: --args-file needs a path'));
      if not ReadArgsFile(Argv[2], ArgsJSON, Err) then Exit(PrintErr_(Err));
    end
    else if (Spec <> '') and (Spec[1] = '@') then
    begin
      if not ReadArgsFile(Copy(Spec, 2, MaxInt), ArgsJSON, Err) then Exit(PrintErr_(Err));
    end
    else
      ArgsJSON := Spec;
    if Trim(ArgsJSON) = '' then ArgsJSON := '{}';
  end;

  if not DiscoverRunningRPC(Port, Token, Host, Err) then
    Exit(PrintErr_('__tool: ' + Err));

  Req := TJsonObject.Create;
  try
    Req.PutStr('token', Token);
    if Catalog then
      Req.PutStr('catalog', CatalogServer)
    else
    begin
      Req.PutStr('name',  ToolName);
      try
        ArgsObj := TJsonObject.Parse(ArgsJSON);
      except
        ArgsObj := nil;
      end;
      (* '{\"limit\":2}': quotes escaped for a command line, which the JSON
         no longer crosses -- the PowerShell `tool` helper pipes it, and a
         single-quoted string keeps the backslashes. Read without them
         when that parses. *)
      if (ArgsObj = nil) and (Pos('\"', ArgsJSON) > 0) then
      try
        ArgsObj := TJsonObject.Parse(StringReplace(ArgsJSON, '\"', '"', [rfReplaceAll]));
      except
        ArgsObj := nil;
      end;
      if ArgsObj = nil then
        Exit(PrintErr_('__tool: args is not valid JSON: ' + Copy(ArgsJSON, 1, 200) + ArgsHint));
      Req.PutObject('args', ArgsObj);
    end;

    Client := TIdTCPClient.Create(nil);
    try
      { Host comes from the discovery file, NOT a hardcoded loopback:
        under the Docker shell backend this command runs inside the
        container, where 127.0.0.1 is the container itself and the
        parent's RPC server is across a network namespace. The parent
        advertises a host it can be reached at (host.docker.internal);
        the field is absent, and this stays 127.0.0.1, for every
        host-namespace backend. }
      Client.Host := Host;
      Client.Port := Port;
      Client.ConnectTimeout := 5000;
      try
        Client.Connect;
      except
        on E: Exception do
          Exit(PrintErr_('__tool: connect to ' + Host + ':' + IntToStr(Port) +
                         ' failed: ' + E.Message));
      end;
      try
        SetToolRPCTextEncoding(Client.IOHandler);
        Client.IOHandler.WriteLn(Req.ToJSON);
        Response := Client.IOHandler.ReadLn(LF, 60000);
      finally
        try Client.Disconnect; except end;
      end;
    finally
      Client.Free;
    end;

    if Trim(Response) = '' then
      Exit(PrintErr_('__tool: empty response from server'));
    try
      Resp := TJsonObject.Parse(Response);
    except
      Resp := nil;
    end;
    if Resp = nil then
      Exit(PrintErr_('__tool: response is not valid JSON: ' +
                     Copy(Response, 1, 200)));
    try
      ResultText := Resp.GetStr('result', '');
      RespErr    := Resp.GetStr('err',    '');
    finally
      Resp.Free;
    end;

    if RespErr <> '' then
    begin
      WriteLn(ErrOutput, RespErr);
      Exit(1);
    end;
    Write(ResultText);
    if (ResultText = '') or (ResultText[Length(ResultText)] <> #10) then
      WriteLn;
    Result := 0;
  finally
    Req.Free;
  end;
end;

end.
