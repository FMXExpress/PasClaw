(*
  PasClaw.Tools.WebFetch - registers the web_fetch tool.

  Fetches an arbitrary HTTP/HTTPS URL with TIdHTTP, follows redirects
  (capped at 5), and converts the response body to plain text via
  PasClaw.Search.HTMLText. Default text cap is 50 KB to keep one
  page from blowing the model's context; an explicit `max_chars`
  argument can raise or lower it.

  Schema:
    {
      "url":       "<string, required>",
      "max_chars": <integer, optional, default 50000>
    }

  Safety: refuses non-http/https schemes (no file://, ftp://,
  data://) so a misbehaving model can't read local files via this
  path -- it would have to go through fs_read which is sandbox-
  governed.

  Out of scope for Wave 1 (deferred to a later PR):
    - SSRF protection (block requests to RFC1918 / loopback /
      link-local) -- picoclaw does this; PasClaw will when somebody
      actually deploys a public-facing agent.
    - Markdown conversion. The current strip-tags output is enough
      for the model to read.
    - User-Agent overrides per-request.
*)
unit PasClaw.Tools.WebFetch;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

procedure RegisterWebFetchTool(R: TToolRegistry);

{ A text GET through the same gates web_fetch uses -- scheme check, the
  SSRF pre-check and the redirect guard -- for callers that are not the
  model: the `instructions` URLs the system prompt loads. Body is the
  UTF-8 decoded response, cut at MaxBytes -- the download stops there,
  so no more than MaxBytes is ever held (MaxBytes <= 0: no cap). False
  with Err on refusal, network failure or a non-2xx status. }
function FetchTextGuarded(const URL: string; MaxBytes: Integer;
                          out Body, Err: string): Boolean;

(* The bytes at an https:// URL a client handed the gateway (an image
   part's URL), for a caller that is not the model. Always guarded,
   whatever sandbox.block_private_networks says: the SSRF pre-check on
   the URL and on every redirect (a private, loopback or link-local
   address is refused; so is a redirect off https). False with Err on
   refusal, network failure, a non-2xx status, or a body over MaxBytes
   -- the download stops there. *)
function FetchBytesGuarded(const URL: string; MaxBytes: Integer;
                           out Bytes: TBytes; out Err: string): Boolean;

implementation

uses
  Classes,
  PasClaw.JSON,
  PasClaw.Utils,     { Utf8SafeTruncate }
  PasClaw.Logger,
  PasClaw.Providers.HTTP,
  PasClaw.Search.HTMLText,
  PasClaw.Net.SSRF,
  PasClaw.Tools.Sandbox;

type
  (* Redirect guard hooked into PasClaw.Providers.HTTP. Runs URLIsLocal
     on every 3xx target so a public→private redirect can't smuggle a
     request past the pre-check. Setting Allow := False aborts the
     redirect chain -- the wrapper raises with Reason, and the outer
     try/except in Tool_WebFetch surfaces it as the same "SSRF
     blocked" string a direct hit would produce. *)
  TWebFetchRedirectGuard = class
  public
    { guard every redirect, whatever NetworkBlockingActive says, and
      refuse one that leaves https (FetchBytesGuarded) }
    Always: Boolean;
    procedure OnRedirect(var Dest: string;
                          var Allow: Boolean;
                          var Reason: string);
  end;

function IsAbsoluteHttpURL(const S: string): Boolean;
{ True iff S has an http:// or https:// scheme. Anything else is
  either path-relative ("/login", "next.html") or protocol-relative
  ("//cdn.example.com/a"). The wrapper hands OnRedirect whatever the
  server's Location header said -- which is frequently a bare path,
  NOT a full URL. Codex PR #85 P2 caught that we were rejecting
  "/login" as malformed. }
begin
  Result := (Length(S) >= 7) and
            (SameText(Copy(S, 1, 7),  'http://')  or
             (Length(S) >= 8) and SameText(Copy(S, 1, 8), 'https://'));
end;

procedure TWebFetchRedirectGuard.OnRedirect(var Dest: string;
                                              var Allow: Boolean;
                                              var Reason: string);
var
  Why: string;
begin
  Allow := True;
  if not (Always or NetworkBlockingActive) then Exit;
  if Always and IsAbsoluteHttpURL(Dest) and not SameText(Copy(Dest, 1, 8), 'https://') then
  begin
    Allow := False;
    Reason := 'redirect to ' + Dest + ' refused (not https)';
    Exit;
  end;

  { Same-origin redirects retain the host that already passed the
    pre-check. Two flavours:
      "/path/next"     -- path-relative; same scheme, host, port.
      "next.html"      -- path-relative without leading slash; same.
    A protocol-relative URL ("//cdn.example.com/a") DOES change
    host so we still pass it through URLIsLocal -- ExtractHost
    handles those since "//" parses as an authority without a
    scheme, and a bare authority is enough to read the host. }
  if not IsAbsoluteHttpURL(Dest) then
  begin
    if (Length(Dest) >= 2) and (Dest[1] = '/') and (Dest[2] = '/') then
    begin
      { Protocol-relative. Synthesise an http:// prefix purely for
        the parse -- the underlying client will re-prefix with the
        current URL's scheme before connecting. }
      if URLIsLocal('http:' + Dest, Why) then
      begin
        Allow := False;
        Reason := Format(
          'SSRF: protocol-relative redirect to %s refused (%s; ' +
          'flip sandbox.block_private_networks=false in config.json to allow)',
          [Dest, Why]);
      end;
      Exit;
    end;
    { Path-relative -- same host as the request that just passed
      the check. Let the request proceed. }
    Exit;
  end;

  if URLIsLocal(Dest, Why) then
  begin
    Allow := False;
    Reason := Format('SSRF: redirect to %s refused (%s; ' +
      'flip sandbox.block_private_networks=false in config.json to allow)',
      [Dest, Why]);
  end;
end;

const
  DEFAULT_MAX_CHARS = 50000;
  HARD_MAX_CHARS    = 200000;

function ParseStringArg(const ArgsJSON, Field: string; out V: string): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  V := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      V := Obj.GetStr(Field, '');
      Result := V <> '';
    finally
      Obj.Free;
    end;
  except
    Result := False;
  end;
end;

function ParseIntArg(const ArgsJSON, Field: string; Default: Integer): Integer;
var
  Obj: TJsonObject;
begin
  Result := Default;
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      if Obj.Has(Field) then Result := Obj.GetInt(Field, Default);
    finally
      Obj.Free;
    end;
  except
    Result := Default;
  end;
end;

function LowerStartsWith(const S, Prefix: string): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and
            SameText(Copy(S, 1, Length(Prefix)), Prefix);
end;

function EnsureParentDir(const Path: string; out ErrMsg: string): Boolean;
var
  Dir: string;
begin
  Result := True;
  ErrMsg := '';
  Dir := ExtractFilePath(Path);
  if (Dir <> '') and not DirectoryExists(Dir) then
    if not ForceDirectories(Dir) then
    begin
      ErrMsg := 'web_fetch: cannot create parent directory: ' + Dir;
      Result := False;
    end;
end;

function ReadPreviewBytes(const Path: string; MaxBytes: Integer): TBytes;
{ Read up to MaxBytes from Path for the receipt preview. Used after a
  binary-safe stream download where Resp.Body is empty. }
var
  FS: TFileStream;
  N: Int64;
begin
  SetLength(Result, 0);
  if not FileExists(Path) then Exit;
  try
    FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
    try
      N := FS.Size;
      if N > MaxBytes then N := MaxBytes;
      SetLength(Result, N);
      if N > 0 then FS.ReadBuffer(Result[0], N);
    finally
      FS.Free;
    end;
  except
    SetLength(Result, 0);
  end;
end;

function LooksTextual(const ContentType: string): Boolean;
begin
  Result := (Pos('text/', ContentType) = 1) or
            (Pos('application/json',       ContentType) > 0) or
            (Pos('application/xml',        ContentType) > 0) or
            (Pos('application/javascript', ContentType) > 0) or
            (Pos('application/xhtml',      ContentType) > 0);
end;

type
  (* The response body, kept to at most Limit bytes WHILE it downloads.

     FetchTextGuarded used to download into a TMemoryStream and cut at
     MaxBytes afterwards, so an instructions URL answering with a huge
     body -- or one that never ends -- was buffered whole before the cap
     applied: unbounded memory for a ~128 KB budget. (Codex P2 on #614.)
     Here the write that would cross the limit keeps what fits, sets
     Full and raises, which ends the transfer: Indy offers no cancel hook
     on the content stream, so this is the same exception-unwind
     TEventStream in PasClaw.Client.Api uses.

     Indy pre-sizes its target from Content-Length (AdjustStreamSize sets
     Size), which on a memory stream reserves the whole declared length
     before a byte arrives. SetSize is a no-op here, and Seek answers 0
     like the other sink streams in this codebase: a declared length is
     the server's claim, not memory to hand it -- nor, past 2 GB, a reason
     for TStream's own SetSize to raise and fail the fetch. *)
  TCappedBodyStream = class(TStream)
  private
    FData:  TBytes;
    FLen:   Integer;
    FLimit: Integer;
    FFull:  Boolean;
  protected
    procedure SetSize(const NewSize: Int64); override;
  public
    constructor Create(ALimit: Integer);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
    function Bytes: TBytes;
    property Full: Boolean read FFull;
  end;

constructor TCappedBodyStream.Create(ALimit: Integer);
begin
  inherited Create;
  if ALimit > 0 then FLimit := ALimit else FLimit := MaxInt;
end;

function TCappedBodyStream.Write(const Buffer; Count: Longint): Longint;
var
  Take, NewCap: Integer;
begin
  Result := Count;
  if Count <= 0 then Exit;
  Take := Count;
  if Take > FLimit - FLen then Take := FLimit - FLen;
  if Take > 0 then
  begin
    if FLen + Take > Length(FData) then
    begin
      NewCap := Length(FData) * 2;
      if NewCap < FLen + Take then NewCap := FLen + Take;
      if NewCap > FLimit then NewCap := FLimit;
      SetLength(FData, NewCap);
    end;
    Move(Buffer, FData[FLen], Take);
    Inc(FLen, Take);
  end;
  if Take < Count then
  begin
    FFull := True;
    raise EAbort.CreateFmt('response body over %d bytes; cut there', [FLimit]);
  end;
end;

function TCappedBodyStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TCappedBodyStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

procedure TCappedBodyStream.SetSize(const NewSize: Int64);
begin
  { Deliberately nothing: see the type comment. }
end;

function TCappedBodyStream.Bytes: TBytes;
begin
  Result := Copy(FData, 0, FLen);
end;

{ The response's Content-Length, or -1 when it has none (or is chunked,
  where the header would not describe the body). }
function DeclaredContentLength(const H: THeaderPairs): Int64;
var
  i: Integer;
begin
  Result := -1;
  for i := 0 to High(H) do
    if SameText(H[i].Name, 'Transfer-Encoding') and
       (Pos('chunked', LowerCase(H[i].Value)) > 0) then
      Exit(-1);
  for i := 0 to High(H) do
    if SameText(H[i].Name, 'Content-Length') then
      Result := StrToInt64Def(Trim(H[i].Value), -1);
end;

function FetchTextGuarded(const URL: string; MaxBytes: Integer;
                          out Body, Err: string): Boolean;
var
  Guard: TWebFetchRedirectGuard;
  Resp: THTTPResult;
  Headers: array of THeaderPair;
  Sink: TCappedBodyStream;
  Declared: Int64;
begin
  Result := False;
  Body := '';
  Err := '';
  SetLength(Headers, 0);
  if not (LowerStartsWith(URL, 'http://') or LowerStartsWith(URL, 'https://')) then
  begin
    Err := 'only http:// and https:// URLs';
    Exit;
  end;
  if NetworkBlockingActive and URLIsLocal(URL, Err) then
  begin
    Err := 'SSRF: ' + URL + ' refused (' + Err + ')';
    Exit;
  end;
  Err := '';
  Resp := Default(THTTPResult);
  Guard := TWebFetchRedirectGuard.Create;
  Sink := TCappedBodyStream.Create(MaxBytes);
  try
    try
      Resp := GetURLToStreamGuarded(URL, Sink, Headers, 20,
                                    'Mozilla/5.0 (PasClaw instructions)', 'text/*, */*',
                                    Guard.OnRedirect);
    except
      on E: Exception do
        if not Sink.Full then
        begin
          Err := E.Message;
          Exit;
        end;
    end;
    (* A full sink ended the transfer on purpose, and the body is cut at
       MaxBytes as documented. The client wrapper reports that abort as
       an error -- Indy with the status it had already read, the
       System.Net backend with status 0 -- so 0 counts as success here;
       a real error status still fails. *)
    if not (Sink.Full and (Resp.StatusCode = 0)) and
       ((Resp.StatusCode < 200) or (Resp.StatusCode >= 300)) then
    begin
      Err := 'HTTP ' + IntToStr(Resp.StatusCode);
      if Resp.ErrorMsg <> '' then Err := Err + ': ' + Resp.ErrorMsg;
      Exit;
    end;
    (* Under the cap, a transfer that died mid-body is a failure: what
       arrived is a fragment, and the caller caches a success for a day as
       the project's instructions (a failure serves the stale copy, if
       any, instead). Two ways it shows: an error with a 2xx status (a
       read timeout), or -- since Indy stops quietly when the peer hangs
       up -- fewer bytes than the response declared. *)
    if not Sink.Full then
    begin
      if Resp.ErrorMsg <> '' then
      begin
        Err := Resp.ErrorMsg;
        Exit;
      end;
      Declared := DeclaredContentLength(Resp.RespHeaders);
      if (Declared >= 0) and (Length(Sink.Bytes) < Declared) then
      begin
        Err := Format('connection closed after %d of %d bytes',
                      [Length(Sink.Bytes), Declared]);
        Exit;
      end;
    end;
    Body := TEncoding.UTF8.GetString(Sink.Bytes);
    Result := True;
  finally
    Sink.Free;
    Guard.Free;
  end;
end;

function FetchBytesGuarded(const URL: string; MaxBytes: Integer;
                           out Bytes: TBytes; out Err: string): Boolean;
var
  Guard: TWebFetchRedirectGuard;
  Resp: THTTPResult;
  Headers: array of THeaderPair;
  Sink: TCappedBodyStream;
  Declared: Int64;
begin
  Result := False;
  SetLength(Bytes, 0);
  Err := '';
  SetLength(Headers, 0);
  if not LowerStartsWith(URL, 'https://') then
  begin
    Err := 'only https:// URLs';
    Exit;
  end;
  if URLIsLocal(URL, Err) then
  begin
    Err := 'refused: ' + Err;
    Exit;
  end;
  Err := '';
  if MaxBytes < 1 then MaxBytes := 1;
  Resp := Default(THTTPResult);
  Guard := TWebFetchRedirectGuard.Create;
  Guard.Always := True;
  { one byte over the cap tells "too large" from "exactly the cap" }
  Sink := TCappedBodyStream.Create(MaxBytes + 1);
  try
    try
      Resp := GetURLToStreamGuarded(URL, Sink, Headers, 20,
                                    'Mozilla/5.0 (PasClaw image fetch)', 'image/*',
                                    Guard.OnRedirect);
    except
      on E: Exception do
        if not Sink.Full then
        begin
          Err := E.Message;
          Exit;
        end;
    end;
    if Sink.Full then
    begin
      Err := Format('larger than the limit of %d bytes', [MaxBytes]);
      Exit;
    end;
    if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
    begin
      Err := 'HTTP ' + IntToStr(Resp.StatusCode);
      if Resp.ErrorMsg <> '' then Err := Err + ': ' + Resp.ErrorMsg;
      Exit;
    end;
    if Resp.ErrorMsg <> '' then
    begin
      Err := Resp.ErrorMsg;
      Exit;
    end;
    Declared := DeclaredContentLength(Resp.RespHeaders);
    if (Declared >= 0) and (Length(Sink.Bytes) < Declared) then
    begin
      Err := Format('connection closed after %d of %d bytes',
                    [Length(Sink.Bytes), Declared]);
      Exit;
    end;
    Bytes := Sink.Bytes;
    Result := True;
  finally
    Sink.Free;
    Guard.Free;
  end;
end;

const
  { what a cut page ends with after '(truncated' }
  TruncatedNote = ' at max_chars; nothing was saved -- raise max_chars, or pass ' +
                  'save_to for the whole body as a workspace file)';

function Tool_WebFetch(const ArgsJSON: string; out ErrMsg: string): string;
var
  URL, SaveTo, SandboxReason, Preview: string;
  MaxChars: Integer;
  RedirectGuard: TWebFetchRedirectGuard;
  Resp: THTTPResult;
  Headers: array of THeaderPair;
  FS: TFileStream;
  Bytes: TBytes;
  WrittenBytes: Int64;
begin
  ErrMsg := '';
  Result := '';
  SetLength(Headers, 0);

  if not ParseStringArg(ArgsJSON, 'url', URL) then
  begin
    ErrMsg := 'missing required argument: url';
    Exit;
  end;
  if not (LowerStartsWith(URL, 'http://') or LowerStartsWith(URL, 'https://')) then
  begin
    ErrMsg := 'web_fetch only supports http:// and https:// URLs';
    Exit;
  end;

  MaxChars := ParseIntArg(ArgsJSON, 'max_chars', DEFAULT_MAX_CHARS);
  if MaxChars < 100           then MaxChars := 100;
  if MaxChars > HARD_MAX_CHARS then MaxChars := HARD_MAX_CHARS;

  { Optional curl -o: when save_to is set, the full response body is
    written to disk and the tool result becomes a small receipt
    instead of the inlined content. The model then uses fs_read /
    fs_grep on the saved file. This skips the max_chars cap entirely
    so the model can pull down arbitrarily large pages / API dumps
    without blowing the context window. }
  ParseStringArg(ArgsJSON, 'save_to', SaveTo);
  if SaveTo <> '' then
  begin
    (* Relative to the workspace, as write_file and read_file resolve it.
       It was opened as given, so relative to the process's own directory:
       a gateway saved `page.html` somewhere else, the receipt said "saved
       to page.html", and read_file / a script in the workspace found no
       such file. *)
    SaveTo := ResolveWorkspacePath(SaveTo);
    if not CanWritePath(SaveTo, SandboxReason) then
    begin
      ErrMsg := 'web_fetch: save_to refused: ' + SandboxReason;
      Exit;
    end;
  end;

  { SSRF pre-check on the initial URL. The redirect guard covers
    subsequent hops; both layers must pass for the request to land. }
  if NetworkBlockingActive then
  begin
    if URLIsLocal(URL, ErrMsg) then
    begin
      ErrMsg := 'web_fetch: SSRF: ' + URL + ' refused (' + ErrMsg +
        '; flip sandbox.block_private_networks=false in config.json to allow)';
      Exit;
    end;
    ErrMsg := '';
  end;

  { save_to: stream bytes straight to disk via the binary-safe wrapper.
    GetURL returns a UTF-8-decoded string, which mangles non-text
    payloads (PDFs, images, archives) on the round trip back through
    TEncoding.UTF8.GetBytes -- losing precisely the use case save_to
    advertises. The receipt + preview are reconstructed from the file
    so the model still gets a sniffable hint. }
  if SaveTo <> '' then
  begin
    if not EnsureParentDir(SaveTo, ErrMsg) then Exit;
    RedirectGuard := TWebFetchRedirectGuard.Create;
    try
      { TFileStream.Create lives OUTSIDE the inner try-finally so its
        FS.Free only runs when Create actually succeeded. The previous
        shape pre-init'd FS := nil + WrittenBytes := 0 to protect a
        single outer try-finally that wrapped both branches -- dcc64
        flagged both inits as H2077 because the assignments after
        TFileStream.Create dominate every flow path it traces. The
        restructure makes the lifetimes match the control flow and
        silences the hint without weakening the safety. }
      try
        FS := TFileStream.Create(SaveTo, fmCreate);
      except
        on E: Exception do
        begin
          ErrMsg := 'web_fetch: write failed: ' + E.Message;
          Exit;
        end;
      end;
      try
        Resp := GetURLToStreamGuarded(URL, FS, Headers, 30,
                                       'Mozilla/5.0 (PasClaw web_fetch)',
                                       '*/*',
                                       RedirectGuard.OnRedirect);
        WrittenBytes := FS.Size;
      finally
        FS.Free;
      end;
    finally
      RedirectGuard.Free;
    end;

    if Resp.ErrorMsg <> '' then
    begin
      ErrMsg := 'web_fetch: HTTP error: ' + Resp.ErrorMsg;
      Exit;
    end;

    Bytes := ReadPreviewBytes(SaveTo, 200);
    if (Length(Bytes) > 0) and LooksTextual(Resp.ContentType) then
      Preview := TEncoding.UTF8.GetString(Bytes)
    else
      Preview := '';

    Result := Format('web_fetch: saved %d bytes to %s (status %d, content-type %s; ' +
                     'read it with read_file or grep_files by that path)',
                     [WrittenBytes, SaveTo, Resp.StatusCode, Resp.ContentType]);
    if Trim(Preview) <> '' then
      Result := Result + sLineBreak + 'preview: ' + Preview
    else if not LooksTextual(Resp.ContentType) then
      Result := Result + sLineBreak + 'preview: (binary content)';
    LogDebug('web_fetch url=%s bytes_in=%d saved_to=%s',
             [URL, WrittenBytes, SaveTo]);
    Exit;
  end;

  RedirectGuard := TWebFetchRedirectGuard.Create;
  try
    Resp := GetURL(URL, Headers, 30,
                   'Mozilla/5.0 (PasClaw web_fetch)',
                   'text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.5',
                   RedirectGuard.OnRedirect);
  finally
    RedirectGuard.Free;
  end;

  if Resp.ErrorMsg <> '' then
  begin
    ErrMsg := 'web_fetch: HTTP error: ' + Resp.ErrorMsg;
    Exit;
  end;

  if (Pos('text/html',             Resp.ContentType) > 0) or
     (Pos('application/xhtml+xml', Resp.ContentType) > 0) or
     (Resp.ContentType = '') then
  begin
    Result := HTMLToText(Resp.Body, MaxChars);
    { the cut text is all there is: say how to get the rest }
    if (Length(Result) > 11) and (Copy(Result, Length(Result) - 10, 11) = '(truncated)') then
      Result := Copy(Result, 1, Length(Result) - 1) + TruncatedNote;
  end
  else if Pos('text/', Resp.ContentType) = 1 then
  begin
    Result := Resp.Body;
    if Length(Result) > MaxChars then
      Result := Utf8SafeTruncate(Result, MaxChars) + #10 + '…(truncated' + TruncatedNote;
  end
  else
  begin
    ErrMsg := Format('web_fetch: unsupported content-type %s (try save_to to download as-is)',
                     [Resp.ContentType]);
    Exit;
  end;

  LogDebug('web_fetch url=%s bytes_in=%d chars_out=%d',
           [URL, Length(Resp.Body), Length(Result)]);
end;

procedure RegisterWebFetchTool(R: TToolRegistry);
var
  T: TTool;
begin
  if R = nil then Exit;
  T.Name        := 'web_fetch';
  T.Description :=
    'Fetch an HTTP/HTTPS URL and return its READABLE PLAIN TEXT: HTML tags ' +
    'are stripped and entities decoded, capped at max_chars (default 50000 ' +
    'characters -- raise it, or use save_to, for more). It does NOT run ' +
    'JavaScript, so a JS-rendered single-page app returns little; for those ' +
    'fetch a raw/API/README URL instead. Pass save_to to write the FULL body ' +
    '(no char cap) to a workspace file -- for large pages or binary ' +
    'downloads -- then read_file / grep_files it; the tool result is just a ' +
    'receipt + short preview when save_to is set.';
  T.Schema      :=
    '{"type":"object",' +
    '"properties":{' +
    '"url":{"type":"string","description":"http:// or https:// URL."},' +
    '"max_chars":{"type":"integer","minimum":100,"maximum":200000,"description":"Inline output char cap (default 50000). Ignored when save_to is set."},' +
    '"save_to":{"type":"string","description":"Optional workspace-relative path. When set, the full response body is written there and the tool returns a receipt only."}' +
    '},"required":["url"]}';
  T.Handler     := Tool_WebFetch;
  T.IsCore      := True;
  { Mutating because save_to writes to the workspace. Without this the
    agent scheduler can run a follow-up fs_read in parallel with the
    in-flight download and observe a half-written file. The plain
    inlined-text path doesn't touch shared state, but tagging at the
    tool level (not per-call) is the only signal the registry exposes. }
  T.Category    := tcMutating;
  R.Register(T);
end;

end.
