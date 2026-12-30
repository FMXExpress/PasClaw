program http11_client;
(*
  A command-line driver for PasClaw.Providers.HTTP, for http11_tests.py:

    http11_client post   <url> <json>   PostJSON
    http11_client stream <url> <json>   PostJSONToStream (what PostSSE uses)
    http11_client put    <url> <json>   PutJSON
    http11_client get    <url>          GetJSONURL

  Prints "status=<code>" and then the body (or the error) on one line
  each, so the script can check what the client sent and what it read.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Providers.HTTP;

var
  Mode, URL, Body, ErrMsg: string;
  R: THTTPResult;
  S: TStringStream;
  Status: Integer;
begin
  if ParamCount < 2 then
  begin
    WriteLn('usage: http11_client post|stream|put|get <url> [json]');
    Halt(2);
  end;
  Mode := ParamStr(1);
  URL := ParamStr(2);
  Body := ParamStr(3);
  if Mode = 'stream' then
  begin
    S := TStringStream.Create('', TEncoding.UTF8);
    try
      PostJSONToStream(URL, Body, S, [], 30, '', 'text/event-stream', Status, ErrMsg);
      WriteLn('status=', Status);
      WriteLn('body=', StringReplace(S.DataString, #10, '\n', [rfReplaceAll]));
      WriteLn('error=', ErrMsg);
    finally
      S.Free;
    end;
    Exit;
  end;
  if Mode = 'post' then R := PostJSON(URL, Body, [], 30)
  else if Mode = 'put' then R := PutJSON(URL, Body, [], 30)
  else R := GetJSONURL(URL, [], 30);
  WriteLn('status=', R.StatusCode);
  WriteLn('body=', StringReplace(R.Body, #10, '\n', [rfReplaceAll]));
  WriteLn('error=', R.ErrorMsg);
end.
