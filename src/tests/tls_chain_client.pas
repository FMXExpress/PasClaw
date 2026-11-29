program tls_chain_client;
(*
  The client half of `make test-tls-chain` (src/tests/tls_chain_tests.py
  runs it, once per environment: the TLS backend is chosen once per
  process). Each command runs in turn and prints one line the script
  checks:

    backend                 BACKEND <name> <description>
    get <url>               GET <status> <body> | GET-ERR <status> <message>
    stream <url>            STREAM <status> writes=<n> gap=<ms> <body> | STREAM-ERR ...
    redirect <url>          REDIRECT <status> hops=<n> <body> | REDIRECT-ERR ...
    indy <url>              INDY <status> <body> | INDY-ERR <message>
                            (a TIdHTTP with PasClaw.Net.TLS's handler, as
                            the relay, `agent --attach` and email use)
    attach <base>           ATTACH ok <version> | ATTACH-ERR <message>
                            (`agent --attach`'s client, TPasClawClient.Ping:
                            GET <base>/v1/health)
    download <url> <file>   DOWNLOAD-OK <bytes> | DOWNLOAD-ERR <message> left=<yes|no>
    model <base> <dir>      MODEL-OK | MODEL-ERR <message>, then
                            MODEL-FILES vocab=<bytes|none> model=<bytes|none>
                            (LocalVector's TModelDownloader: vocab.txt from
                            <base>vocab.txt, model.onnx from <base>model.onnx)

  Messages are put on one line (line breaks become " | ").
*)

{$MODE DELPHI}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  IdHTTP, IdSSL,
  PasClaw.Providers.HTTP,
  PasClaw.Net.TLS,
  PasClaw.Net.Download,
  PasClaw.Client.Api,
  LocalVector.Models,
  LocalVector.Downloader;

type
  { Records how the body arrived: how many writes, and the time from the
    first to the last. A body handed over only at the end is one write
    (or several at once); a streamed one spans the server's pause. }
  TTimedStream = class(TStream)
  public
    Writes: Integer;
    FirstAt, LastAt: TDateTime;
    Data: RawByteString;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
  end;

  TGuard = class
    Hops: Integer;
    procedure OnRedirect(var DestURL: string; var Allow: Boolean; var Reason: string);
  end;

function TTimedStream.Write(const Buffer; Count: Longint): Longint;
var
  Old: Integer;
begin
  if Count > 0 then
  begin
    if Writes = 0 then FirstAt := Now;
    LastAt := Now;
    Inc(Writes);
    Old := Length(Data);
    SetLength(Data, Old + Count);
    Move(Buffer, Data[Old + 1], Count);
  end;
  Result := Count;
end;

function TTimedStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TTimedStream.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  Result := Length(Data);
end;

procedure TGuard.OnRedirect(var DestURL: string; var Allow: Boolean; var Reason: string);
begin
  Inc(Hops);
  Allow := True;
end;

function OneLine(const S: string): string;
begin
  Result := StringReplace(S, #13, '', [rfReplaceAll]);
  Result := Trim(StringReplace(Result, #10, ' | ', [rfReplaceAll]));
end;

function FileBytes(const Path: string): string;
var
  F: TFileStream;
begin
  if not FileExists(Path) then Exit('none');
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Result := IntToStr(F.Size);
  finally
    F.Free;
  end;
end;

procedure DoGet(const URL: string);
var
  R: THTTPResult;
begin
  R := GetURL(URL, [], 15, '', '', nil);
  if (R.StatusCode = 200) and (R.ErrorMsg = '') then
    WriteLn('GET ', R.StatusCode, ' ', OneLine(R.Body))
  else
    WriteLn('GET-ERR ', R.StatusCode, ' ', OneLine(R.ErrorMsg));
end;

procedure DoStream(const URL: string);
var
  S: TTimedStream;
  Status: Integer;
  Err: string;
begin
  S := TTimedStream.Create;
  try
    if PostJSONToStream(URL, '{"stream":true}', S, [], 15, '', 'text/event-stream',
                        Status, Err) then
      WriteLn('STREAM ', Status, ' writes=', S.Writes, ' gap=',
              MilliSecondsBetween(S.LastAt, S.FirstAt), ' ', OneLine(string(S.Data)))
    else
      WriteLn('STREAM-ERR ', Status, ' ', OneLine(Err));
  finally
    S.Free;
  end;
end;

procedure DoRedirect(const URL: string);
var
  G: TGuard;
  R: THTTPResult;
begin
  G := TGuard.Create;
  try
    R := GetURL(URL, [], 15, '', '', G.OnRedirect);
    if (R.StatusCode = 200) and (R.ErrorMsg = '') then
      WriteLn('REDIRECT ', R.StatusCode, ' hops=', G.Hops, ' ', OneLine(R.Body))
    else
      WriteLn('REDIRECT-ERR ', R.StatusCode, ' ', OneLine(R.ErrorMsg));
  finally
    G.Free;
  end;
end;

procedure DoIndy(const URL: string);
var
  Http: TIdHTTP;
  Err, Body: string;
begin
  Http := TIdHTTP.Create(nil);
  try
    Http.ConnectTimeout := 15000;
    Http.ReadTimeout := 15000;
    Http.IOHandler := NewTLSClientIOHandler(Http, Err);
    try
      Body := Http.Get(URL);
      WriteLn('INDY ', Http.ResponseCode, ' ', OneLine(Body));
    except
      on E: Exception do
        WriteLn('INDY-ERR ', OneLine(E.Message));
    end;
  finally
    Http.Free;
  end;
end;

procedure DoAttach(const Base: string);
var
  C: TPasClawClient;
  V: string;
begin
  C := TPasClawClient.Create(Base);
  try
    if C.Ping(V) then
      WriteLn('ATTACH ok ', V)
    else
      WriteLn('ATTACH-ERR ', OneLine(C.LastError));
  finally
    C.Free;
  end;
end;

procedure DoDownload(const URL, Path: string);
begin
  try
    DownloadURLToFile(URL, Path, 'tls-chain-test');
    WriteLn('DOWNLOAD-OK ', FileBytes(Path));
  except
    on E: Exception do
    begin
      Write('DOWNLOAD-ERR ', OneLine(E.Message), ' left=');
      if FileExists(Path) then WriteLn('yes') else WriteLn('no');
    end;
  end;
end;

procedure DoModel(const Base, Dir: string);
var
  Spec: TModelSpec;
  D: TModelDownloader;
begin
  Spec := Default(TModelSpec);
  Spec.Key := 'test';
  Spec.DisplayName := 'test';
  Spec.BaseURL := Base;
  Spec.VocabRelURL := 'vocab.txt';
  Spec.ModelRelURL := 'model.onnx';
  D := TModelDownloader.Create(Spec, Dir);
  try
    try
      D.EnsureFiles;
      WriteLn('MODEL-OK');
    except
      on E: Exception do
        WriteLn('MODEL-ERR ', OneLine(E.Message));
    end;
    WriteLn('MODEL-FILES vocab=', FileBytes(D.VocabPath), ' model=', FileBytes(D.ModelPath));
  finally
    D.Free;
  end;
end;

var
  i: Integer;
  Cmd: string;
begin
  i := 1;
  while i <= ParamCount do
  begin
    Cmd := ParamStr(i);
    if Cmd = 'backend' then
    begin
      WriteLn('BACKEND ', TLSBackendName(TLSBackend), ' ', OneLine(TLSBackendDescription));
      Inc(i);
    end
    else if (Cmd = 'get') and (i < ParamCount) then
    begin
      DoGet(ParamStr(i + 1));
      Inc(i, 2);
    end
    else if (Cmd = 'stream') and (i < ParamCount) then
    begin
      DoStream(ParamStr(i + 1));
      Inc(i, 2);
    end
    else if (Cmd = 'redirect') and (i < ParamCount) then
    begin
      DoRedirect(ParamStr(i + 1));
      Inc(i, 2);
    end
    else if (Cmd = 'indy') and (i < ParamCount) then
    begin
      DoIndy(ParamStr(i + 1));
      Inc(i, 2);
    end
    else if (Cmd = 'attach') and (i < ParamCount) then
    begin
      DoAttach(ParamStr(i + 1));
      Inc(i, 2);
    end
    else if (Cmd = 'download') and (i + 1 < ParamCount) then
    begin
      DoDownload(ParamStr(i + 1), ParamStr(i + 2));
      Inc(i, 3);
    end
    else if (Cmd = 'model') and (i + 1 < ParamCount) then
    begin
      DoModel(ParamStr(i + 1), ParamStr(i + 2));
      Inc(i, 3);
    end
    else
    begin
      WriteLn('usage: tls_chain_client (backend | get URL | stream URL | redirect URL | ',
              'indy URL | attach BASE | download URL FILE | model BASE DIR)...');
      Halt(2);
    end;
  end;
end.
