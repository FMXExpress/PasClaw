(*
  PasClaw.Net.Download - file downloads through PasClaw's HTTP layer.

  `pasclaw memory provision` (and the gateway's provisioning job) fetch
  sqlite-vec, ONNX Runtime and the embedding model. Under Free Pascal
  those downloads used fphttpclient + opensslsockets, whose OpenSSL
  loader (FPC 3.2.2) knows OpenSSL up to 1.1 only -- on a system with
  OpenSSL 3 they failed with "Could not initialize OpenSSL library".
  They now go through PasClaw.Providers.HTTP like every other request,
  so they get its TLS backend (on Linux: OpenSSL 3/4, a bundled 1.0.2,
  or libcurl -- PasClaw.Net.TLS), its proxy handling, and on FreePascalOS
  its libhttp.

  A download raises when it does not end with the whole file: no answer,
  an answer that is not 2xx, or a 2xx whose body did not arrive whole --
  the transport said so (ErrorMsg), or fewer bytes came than the
  Content-Length promised (Indy takes a connection closed early as the
  end of the body). DownloadURLToFile then deletes what it wrote, so a
  part never passes for the whole.

  Used by the FPC branches of LocalVector.Downloader, .OrtProvision,
  .VecProvision and PasClaw.Memory.OrtPosix; their Delphi branches keep
  System.Net.HttpClient.
*)
unit PasClaw.Net.Download;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  EDownloadFailed = class(Exception)
  public
    StatusCode: Integer;
  end;

{ GET URL into Stream (from its current position); redirects followed.
  Raises EDownloadFailed unless the whole body arrived. }
procedure DownloadURLToStream(const URL: string; Stream: TStream;
                              const UserAgent: string);

{ GET URL into the file DestPath (created or replaced). Raises
  EDownloadFailed unless the whole body arrived, and then leaves no file. }
procedure DownloadURLToFile(const URL, DestPath: string;
                            const UserAgent: string);

implementation

uses
  PasClaw.Providers.HTTP;

const
  { Seconds to connect, and the longest wait for the next bytes -- not a
    cap on the whole download. FreePascalOS: libhttp's own default. }
  DownloadTimeoutSeconds = {$IFDEF FREEPASCALOS}0{$ELSE}120{$ENDIF};

function HeaderValue(const R: THTTPResult; const Name: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(R.RespHeaders) do
    if SameText(R.RespHeaders[i].Name, Name) then
      Exit(Trim(R.RespHeaders[i].Value));
end;

procedure Fail(Status: Integer; const Msg: string);
var
  E: EDownloadFailed;
begin
  E := EDownloadFailed.Create(Msg);
  E.StatusCode := Status;
  raise E;
end;

procedure DownloadURLToStream(const URL: string; Stream: TStream;
                              const UserAgent: string);
var
  R: THTTPResult;
  Start, Got, Promised: Int64;
  Encoding: string;
begin
  Start := Stream.Position;
  R := GetURLToStreamGuarded(URL, Stream, [], DownloadTimeoutSeconds,
                             UserAgent, '*/*', nil);
  if R.StatusCode <= 0 then
  begin
    if R.ErrorMsg <> '' then
      Fail(R.StatusCode, R.ErrorMsg + ' (' + URL + ')')
    else
      Fail(R.StatusCode, 'no answer from ' + URL);
  end;
  if (R.StatusCode < 200) or (R.StatusCode >= 300) then
    Fail(R.StatusCode, Format('HTTP %d for %s', [R.StatusCode, URL]));
  if R.ErrorMsg <> '' then
    Fail(R.StatusCode, Format('Status %d, but the body did not arrive whole: %s',
                              [R.StatusCode, R.ErrorMsg]));
  { The length check is for bodies sent as they are; a transport that
    decodes a compressed body writes more than Content-Length says. }
  Encoding := LowerCase(HeaderValue(R, 'Content-Encoding'));
  Promised := StrToInt64Def(HeaderValue(R, 'Content-Length'), -1);
  Got := Stream.Position - Start;
  if (Promised >= 0) and (Got < Promised) and ((Encoding = '') or (Encoding = 'identity')) then
    Fail(R.StatusCode, Format('Status %d, but the body did not arrive whole: ' +
                              '%d of %d bytes', [R.StatusCode, Got, Promised]));
end;

procedure DownloadURLToFile(const URL, DestPath: string;
                            const UserAgent: string);
var
  FS: TFileStream;
begin
  FS := TFileStream.Create(DestPath, fmCreate);
  try
    try
      DownloadURLToStream(URL, FS, UserAgent);
    finally
      FS.Free;
    end;
  except
    DeleteFile(DestPath);
    raise;
  end;
end;

end.
