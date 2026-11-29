(*
  PasClaw.Net.Curl - HTTP(S) through libcurl, loaded at run time.

  The last of the TLS backends PasClaw.Net.TLS tries on Linux (FPC
  builds): when neither the system's OpenSSL 3/4 (through TaurusTLS)
  nor a bundled OpenSSL 1.0.2 (through Indy's own handler) can be
  loaded, PasClaw.Providers.HTTP sends its https requests through the
  system's libcurl instead. libcurl.so.4 (or libcurl-gnutls.so.4) is
  opened with dlopen on first use, so the binary has no link-time
  dependency on it and runs where it is missing.

  The shape follows PasClaw.HTTP.FreePascalOS (src/fpos):
    - the response body is handed to the caller's stream as it arrives
      (the write callback), so SSE replies still stream;
    - only a 2xx body reaches the stream; any other answer's body is kept
      (up to 1 MB) and returned in ErrorBody, as Indy keeps it;
    - redirects are followed here, one hop at a time (libcurl's own
      following is off), with the caller's guard asked before each hop
      (web_fetch's SSRF check); credentials are not carried to another
      origin;
    - an answer whose body did not arrive whole (cut off, timed out, or
      the stream would not take it) keeps its status and says so in
      ErrorMsg.

  TLS: 1.2 or 1.3; the server's certificate and host name are checked
  against the system's CA store (libcurl's default), or the PEM file
  named by PASCLAW_CA_FILE / SSL_CERT_FILE instead; PASCLAW_TLS_INSECURE=1
  turns the checks off. The proxy is chosen by PasClaw.Net.TLS's rules
  (HTTPS_PROXY / NO_PROXY, loopback never proxied), not libcurl's.

  Only {$IF DEFINED(FPC) AND DEFINED(LINUX)} code uses this unit.
*)
unit PasClaw.Net.Curl;

{$MODE DELPHI}
{$H+}

interface

uses
  SysUtils, Classes;

type
  { The same shape as PasClaw.Providers.HTTP.THTTPRedirectGuard. }
  TCurlRedirectGuard = procedure(var DestURL: string;
                                 var Allow: Boolean;
                                 var Reason: string) of object;

  TCurlExchange = record
    { What to send. }
    Method: string;
    URL: string;
    HeaderNames: array of string;
    HeaderValues: array of string;
    HasBody: Boolean;
    Body: RawByteString;           { sent as is (UTF-8 for text) }
    ContentType: string;           { of Body }
    UserAgent: string;             { '' = PasClaw's }
    Accept: string;                { '' = */* }
    TimeoutSeconds: Integer;       { connect, and the longest wait for data; 0 = none }
    Proxy: string;                 { '' = no proxy }
    CAFile: string;                { '' = the system's store }
    Insecure: Boolean;             { no certificate / host name checks }
    OnRedirect: TCurlRedirectGuard;
    { What came back. }
    StatusCode: Integer;           { 0 when no answer came }
    RespContentType: string;       { lower case }
    RespNames: array of string;
    RespValues: array of string;
    ErrorMsg: string;              { '' on a 2xx answer that arrived whole }
    ErrorBody: RawByteString;      { the body of an answer that is not 2xx }
  end;

const
  CurlDefaultUserAgent = 'PasClaw/0.1 (+https://github.com/FMXExpress/PasClaw)';
  CurlMaxRedirects = 10;

{ Opens libcurl and checks that it speaks https. Once per process; later
  calls give the first answer. False with Reason when it cannot be had. }
function CurlLoad(out Reason: string): Boolean;

{ libcurl's version string (curl_version()), '' before CurlLoad succeeded. }
function CurlVersion: string;

{ A fresh exchange: no headers, no body. }
function CurlNewExchange(const Method, URL: string; TimeoutSeconds: Integer): TCurlExchange;

{ Adds a header to send. }
procedure CurlAddHeader(var X: TCurlExchange; const Name, Value: string);

{ Sends X; the body of a 2xx answer goes to Sink (nil: dropped). True when
  an answer came back, whatever its status (StatusCode says); False with
  ErrorMsg when none did. CurlLoad must have succeeded. }
function CurlHttpExecute(var X: TCurlExchange; Sink: TStream): Boolean;

implementation

uses
  dynlibs;

const
  CURLOPT_WRITEDATA            = 10001;
  CURLOPT_URL                  = 10002;
  CURLOPT_PROXY                = 10004;
  CURLOPT_ERRORBUFFER          = 10010;
  CURLOPT_WRITEFUNCTION        = 20011;
  CURLOPT_POSTFIELDS           = 10015;
  CURLOPT_USERAGENT            = 10018;
  CURLOPT_LOW_SPEED_LIMIT      = 19;
  CURLOPT_LOW_SPEED_TIME       = 20;
  CURLOPT_HTTPHEADER           = 10023;
  CURLOPT_HEADERDATA           = 10029;
  CURLOPT_SSLVERSION           = 32;
  CURLOPT_CUSTOMREQUEST        = 10036;
  CURLOPT_POST                 = 47;
  CURLOPT_FOLLOWLOCATION       = 52;
  CURLOPT_SSL_VERIFYPEER       = 64;
  CURLOPT_CAINFO               = 10065;
  CURLOPT_CONNECTTIMEOUT       = 78;
  CURLOPT_HEADERFUNCTION       = 20079;
  CURLOPT_SSL_VERIFYHOST       = 81;
  CURLOPT_CAPATH               = 10097;
  CURLOPT_NOSIGNAL             = 99;
  CURLOPT_POSTFIELDSIZE_LARGE  = 30120;
  CURLOPT_SUPPRESS_CONNECT_HEADERS = 265;   { libcurl 7.54.0 and later }

  CURLINFO_RESPONSE_CODE       = $200002;
  CURLINFO_REDIRECT_URL        = $10001F;

  CURL_SSLVERSION_TLSv1_2      = 6;    { 1.2 or later }
  CURL_GLOBAL_ALL              = 3;
  CURL_VERSION_SSL             = 1 shl 2;
  CURLE_OK                     = 0;
  CURL_ERROR_SIZE              = 256;

type
  PCurlSList = Pointer;

  { The leading fields of curl_version_info_data, which every libcurl has
    had since the struct appeared (age 0). }
  TCurlVersionInfo = record
    Age: LongInt;
    Version: PAnsiChar;
    VersionNum: LongWord;
    Host: PAnsiChar;
    Features: LongInt;
    SSLVersion: PAnsiChar;
    SSLVersionNum: NativeInt;
    LibzVersion: PAnsiChar;
    Protocols: PPAnsiChar;
  end;
  PCurlVersionInfo = ^TCurlVersionInfo;

  TCurlGlobalInit   = function(Flags: NativeInt): Integer; cdecl;
  TCurlEasyInit     = function: Pointer; cdecl;
  TCurlEasySetopt   = function(H: Pointer; Option: Integer): Integer; cdecl; varargs;
  TCurlEasyPerform  = function(H: Pointer): Integer; cdecl;
  TCurlEasyGetinfo  = function(H: Pointer; Info: Integer): Integer; cdecl; varargs;
  TCurlEasyCleanup  = procedure(H: Pointer); cdecl;
  TCurlEasyReset    = procedure(H: Pointer); cdecl;
  TCurlEasyStrerror = function(Code: Integer): PAnsiChar; cdecl;
  TCurlSListAppend  = function(List: PCurlSList; S: PAnsiChar): PCurlSList; cdecl;
  TCurlSListFreeAll = procedure(List: PCurlSList); cdecl;
  TCurlVersionFn    = function: PAnsiChar; cdecl;
  TCurlVersionInfoFn = function(Stamp: Integer): PCurlVersionInfo; cdecl;

var
  GLock: TRTLCriticalSection;
  GTried: Boolean = False;
  GLoaded: Boolean = False;
  GReason: string = '';
  GLib: TLibHandle = NilHandle;
  curl_global_init: TCurlGlobalInit;
  curl_easy_init: TCurlEasyInit;
  curl_easy_setopt: TCurlEasySetopt;
  curl_easy_perform: TCurlEasyPerform;
  curl_easy_getinfo: TCurlEasyGetinfo;
  curl_easy_cleanup: TCurlEasyCleanup;
  curl_easy_reset: TCurlEasyReset;
  curl_easy_strerror: TCurlEasyStrerror;
  curl_slist_append: TCurlSListAppend;
  curl_slist_free_all: TCurlSListFreeAll;
  curl_version: TCurlVersionFn;
  curl_version_info: TCurlVersionInfoFn;

function DoLoad(out Reason: string): Boolean;
const
  Names: array[0..1] of string = ('libcurl.so.4', 'libcurl-gnutls.so.4');

  function Bind(const Name: string): Pointer;
  begin
    Result := GetProcAddress(GLib, Name);
    if Result = nil then
      raise Exception.Create(Name + ' missing');
  end;

var
  i: Integer;
  Info: PCurlVersionInfo;
  P: PPAnsiChar;
  HasHttps: Boolean;
begin
  Result := False;
  Reason := '';
  for i := Low(Names) to High(Names) do
  begin
    GLib := LoadLibrary(Names[i]);
    if GLib <> NilHandle then Break;
  end;
  if GLib = NilHandle then
  begin
    Reason := 'libcurl.so.4 not found';
    Exit;
  end;
  try
    curl_global_init    := TCurlGlobalInit(Bind('curl_global_init'));
    curl_easy_init      := TCurlEasyInit(Bind('curl_easy_init'));
    curl_easy_setopt    := TCurlEasySetopt(Bind('curl_easy_setopt'));
    curl_easy_perform   := TCurlEasyPerform(Bind('curl_easy_perform'));
    curl_easy_getinfo   := TCurlEasyGetinfo(Bind('curl_easy_getinfo'));
    curl_easy_cleanup   := TCurlEasyCleanup(Bind('curl_easy_cleanup'));
    curl_easy_reset     := TCurlEasyReset(Bind('curl_easy_reset'));
    curl_easy_strerror  := TCurlEasyStrerror(Bind('curl_easy_strerror'));
    curl_slist_append   := TCurlSListAppend(Bind('curl_slist_append'));
    curl_slist_free_all := TCurlSListFreeAll(Bind('curl_slist_free_all'));
    curl_version        := TCurlVersionFn(Bind('curl_version'));
    curl_version_info   := TCurlVersionInfoFn(Bind('curl_version_info'));
  except
    on E: Exception do
    begin
      Reason := 'libcurl: ' + E.Message;
      UnloadLibrary(GLib);
      GLib := NilHandle;
      Exit;
    end;
  end;
  { A libcurl built without TLS, or without https, is no use here. }
  Info := curl_version_info(0);
  HasHttps := False;
  if (Info <> nil) and ((Info^.Features and CURL_VERSION_SSL) <> 0) then
  begin
    P := Info^.Protocols;
    while (P <> nil) and (P^ <> nil) do
    begin
      if StrIComp(P^, 'https') = 0 then HasHttps := True;
      Inc(P);
    end;
  end;
  if not HasHttps then
  begin
    Reason := string(curl_version()) + ' has no https';
    UnloadLibrary(GLib);
    GLib := NilHandle;
    Exit;
  end;
  if curl_global_init(CURL_GLOBAL_ALL) <> CURLE_OK then
  begin
    Reason := 'curl_global_init failed';
    UnloadLibrary(GLib);
    GLib := NilHandle;
    Exit;
  end;
  Result := True;
end;

function CurlLoad(out Reason: string): Boolean;
begin
  EnterCriticalSection(GLock);
  try
    if not GTried then
    begin
      GLoaded := DoLoad(GReason);
      GTried := True;
    end;
    Result := GLoaded;
    Reason := GReason;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

function CurlVersion: string;
begin
  if GLoaded then
    Result := string(curl_version())
  else
    Result := '';
end;

function CurlNewExchange(const Method, URL: string; TimeoutSeconds: Integer): TCurlExchange;
begin
  Result := Default(TCurlExchange);
  Result.Method := Method;
  Result.URL := URL;
  Result.TimeoutSeconds := TimeoutSeconds;
end;

procedure CurlAddHeader(var X: TCurlExchange; const Name, Value: string);
var
  N: Integer;
begin
  N := Length(X.HeaderNames);
  SetLength(X.HeaderNames, N + 1);
  SetLength(X.HeaderValues, N + 1);
  X.HeaderNames[N] := Name;
  X.HeaderValues[N] := Value;
end;

type
  { What the callbacks of one hop share: the header block of the answer
    (the last one when there were several -- a proxy's CONNECT answer, a
    100 Continue), and where its body goes. }
  TCurlHop = class
    Sink: TStream;
    Status: Integer;
    StatusLine: string;
    Names, Values: array of string;
    PassOn: Boolean;
    Kept: RawByteString;
    SinkError: string;
  end;

function HeaderCallback(Data: PAnsiChar; Size, NMemb: NativeUInt; UserData: Pointer): NativeUInt; cdecl;
var
  Hop: TCurlHop;
  Line: RawByteString;
  S: string;
  P, N, Code: Integer;
begin
  Result := Size * NMemb;
  Hop := TCurlHop(UserData);
  try
    SetString(Line, Data, Result);
    S := TrimRight(string(Line));
    if S = '' then Exit;
    if (Length(S) > 5) and SameText(Copy(S, 1, 5), 'HTTP/') then
    begin
      { A status line starts a new header block. }
      SetLength(Hop.Names, 0);
      SetLength(Hop.Values, 0);
      P := Pos(' ', S);
      Code := 0;
      if P > 0 then
        Code := StrToIntDef(Copy(Trim(Copy(S, P + 1, MaxInt)), 1, 3), 0);
      Hop.Status := Code;
      Hop.StatusLine := S;
      Hop.PassOn := (Code >= 200) and (Code < 300);
      Hop.Kept := '';
      Exit;
    end;
    P := Pos(':', S);
    if P <= 0 then Exit;
    N := Length(Hop.Names);
    SetLength(Hop.Names, N + 1);
    SetLength(Hop.Values, N + 1);
    Hop.Names[N] := Trim(Copy(S, 1, P - 1));
    Hop.Values[N] := Trim(Copy(S, P + 1, MaxInt));
  except
    Result := 0;   { never let an exception cross libcurl's frames }
  end;
end;

function WriteCallback(Data: PAnsiChar; Size, NMemb: NativeUInt; UserData: Pointer): NativeUInt; cdecl;
var
  Hop: TCurlHop;
  Count, Old: NativeUInt;
begin
  Count := Size * NMemb;
  Result := Count;
  if Count = 0 then Exit;
  Hop := TCurlHop(UserData);
  try
    if Hop.PassOn then
    begin
      if Hop.Sink <> nil then
        Hop.Sink.WriteBuffer(Data^, Count);
    end
    else if Length(Hop.Kept) < 1024 * 1024 then
    begin
      Old := Length(Hop.Kept);
      SetLength(Hop.Kept, Old + Count);
      Move(Data^, Hop.Kept[Old + 1], Count);
    end;
  except
    on E: Exception do
    begin
      Hop.SinkError := E.Message;
      Result := 0;   { libcurl stops the transfer (CURLE_WRITE_ERROR) }
    end;
  end;
end;

function SchemeHostPort(const URL: string): string;
var
  S: string;
  P: Integer;
begin
  S := LowerCase(URL);
  P := Pos('://', S);
  if P = 0 then Exit(S);
  P := P + 3;
  while (P <= Length(S)) and not (S[P] in ['/', '?', '#']) do Inc(P);
  Result := Copy(S, 1, P - 1);
  { userinfo is not part of the origin }
  P := Pos('@', Result);
  if P > 0 then
    Result := Copy(Result, 1, Pos('://', Result) + 2) + Copy(Result, P + 1, MaxInt);
end;

{ Credentials a redirect to another origin must not carry along. }
function IsCredentialHeader(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerCase(Name);
  Result := (N = 'authorization') or (N = 'proxy-authorization') or (N = 'cookie') or
            (N = 'x-api-key') or (N = 'api-key') or (N = 'x-goog-api-key');
end;

function IsRedirect(Status: Integer): Boolean;
begin
  Result := (Status = 301) or (Status = 302) or (Status = 303) or
            (Status = 307) or (Status = 308);
end;

function HasHeader(const Names: array of string; const Name: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(Names) do
    if SameText(Names[i], Name) then Exit(True);
end;

function CurlHttpExecute(var X: TCurlExchange; Sink: TStream): Boolean;
var
  H: Pointer;
  Hop: TCurlHop;
  Headers: PCurlSList;
  ErrBuf: array[0..CURL_ERROR_SIZE] of AnsiChar;
  Code, Hops, i: Integer;
  Status: NativeInt;
  RedirectURL: PAnsiChar;
  CurrentURL, Method, FirstOrigin, Reason, S: string;
  SendBody, DropCredentials, Allow, ConnectHidden: Boolean;
  UA, Line, Tmp: RawByteString;
  Strings: array of RawByteString;   { keeps the option strings alive for the hop }

  function Keep(const V: string): PAnsiChar;
  begin
    SetLength(Strings, Length(Strings) + 1);
    Strings[High(Strings)] := RawByteString(V);   { UTF-8 already }
    Result := PAnsiChar(Strings[High(Strings)]);
  end;

  procedure AddLine(const Name, Value: string);
  begin
    Line := RawByteString(Name + ': ' + Value);
    Headers := curl_slist_append(Headers, PAnsiChar(Line));
  end;

begin
  Result := False;
  X.StatusCode := 0;
  X.RespContentType := '';
  X.ErrorMsg := '';
  X.ErrorBody := '';
  SetLength(X.RespNames, 0);
  SetLength(X.RespValues, 0);
  if not GLoaded then
  begin
    X.ErrorMsg := 'libcurl is not loaded';
    Exit;
  end;
  CurrentURL := X.URL;
  Method := UpperCase(X.Method);
  if Method = '' then Method := 'GET';
  SendBody := X.HasBody;
  FirstOrigin := SchemeHostPort(CurrentURL);
  H := curl_easy_init();
  if H = nil then
  begin
    X.ErrorMsg := 'curl_easy_init failed';
    Exit;
  end;
  try
    Hops := 0;
    while True do
    begin
      curl_easy_reset(H);
      SetLength(Strings, 0);
      Headers := nil;
      Hop := TCurlHop.Create;
      try
        Hop.Sink := Sink;
        FillChar(ErrBuf, SizeOf(ErrBuf), 0);
        DropCredentials := SchemeHostPort(CurrentURL) <> FirstOrigin;

        curl_easy_setopt(H, CURLOPT_URL, Keep(CurrentURL));
        curl_easy_setopt(H, CURLOPT_NOSIGNAL, NativeInt(1));
        curl_easy_setopt(H, CURLOPT_FOLLOWLOCATION, NativeInt(0));
        curl_easy_setopt(H, CURLOPT_ERRORBUFFER, @ErrBuf[0]);
        curl_easy_setopt(H, CURLOPT_HEADERFUNCTION, @HeaderCallback);
        curl_easy_setopt(H, CURLOPT_HEADERDATA, Pointer(Hop));
        curl_easy_setopt(H, CURLOPT_WRITEFUNCTION, @WriteCallback);
        curl_easy_setopt(H, CURLOPT_WRITEDATA, Pointer(Hop));
        { Indy's semantics: ConnectTimeout, and ReadTimeout as the longest
          wait for the next bytes -- not a cap on the whole transfer, which
          would cut off a long stream or a big download. }
        if X.TimeoutSeconds > 0 then
        begin
          curl_easy_setopt(H, CURLOPT_CONNECTTIMEOUT, NativeInt(X.TimeoutSeconds));
          curl_easy_setopt(H, CURLOPT_LOW_SPEED_LIMIT, NativeInt(1));
          curl_easy_setopt(H, CURLOPT_LOW_SPEED_TIME, NativeInt(X.TimeoutSeconds));
        end;
        curl_easy_setopt(H, CURLOPT_SSLVERSION, NativeInt(CURL_SSLVERSION_TLSv1_2));
        if X.Insecure then
        begin
          curl_easy_setopt(H, CURLOPT_SSL_VERIFYPEER, NativeInt(0));
          curl_easy_setopt(H, CURLOPT_SSL_VERIFYHOST, NativeInt(0));
        end
        else
        begin
          curl_easy_setopt(H, CURLOPT_SSL_VERIFYPEER, NativeInt(1));
          curl_easy_setopt(H, CURLOPT_SSL_VERIFYHOST, NativeInt(2));
          if X.CAFile <> '' then
          begin
            { That file instead of the system's store, not as well. }
            curl_easy_setopt(H, CURLOPT_CAINFO, Keep(X.CAFile));
            curl_easy_setopt(H, CURLOPT_CAPATH, PAnsiChar(nil));
          end;
        end;
        { '' turns libcurl's own reading of the proxy variables off. }
        curl_easy_setopt(H, CURLOPT_PROXY, Keep(X.Proxy));
        { A proxy's answer to CONNECT ("200 Connection established") is not
          the origin's: keep it out of the header callback, whose status is
          the fallback below. A libcurl too old to hide it (before 7.54)
          gets no fallback behind a proxy. }
        ConnectHidden := (X.Proxy = '') or
          (curl_easy_setopt(H, CURLOPT_SUPPRESS_CONNECT_HEADERS, NativeInt(1)) = CURLE_OK);
        if X.UserAgent <> '' then
          UA := RawByteString(X.UserAgent)
        else
          UA := CurlDefaultUserAgent;
        curl_easy_setopt(H, CURLOPT_USERAGENT, PAnsiChar(UA));

        for i := 0 to High(X.HeaderNames) do
          if not (DropCredentials and IsCredentialHeader(X.HeaderNames[i])) then
            AddLine(X.HeaderNames[i], X.HeaderValues[i]);
        if not HasHeader(X.HeaderNames, 'Accept') then
        begin
          if X.Accept <> '' then AddLine('Accept', X.Accept)
          else AddLine('Accept', '*/*');
        end;
        if SendBody then
        begin
          if (X.ContentType <> '') and not HasHeader(X.HeaderNames, 'Content-Type') then
            AddLine('Content-Type', X.ContentType);
          { The body goes at once; no 100-continue round trip. }
          Tmp := 'Expect:';
          Headers := curl_slist_append(Headers, PAnsiChar(Tmp));
          curl_easy_setopt(H, CURLOPT_POST, NativeInt(1));
          if Length(X.Body) > 0 then
            curl_easy_setopt(H, CURLOPT_POSTFIELDS, PAnsiChar(X.Body))
          else
            curl_easy_setopt(H, CURLOPT_POSTFIELDS, PAnsiChar(''));
          curl_easy_setopt(H, CURLOPT_POSTFIELDSIZE_LARGE, Int64(Length(X.Body)));
          if Method <> 'POST' then
            curl_easy_setopt(H, CURLOPT_CUSTOMREQUEST, Keep(Method));
        end
        else if Method <> 'GET' then
          curl_easy_setopt(H, CURLOPT_CUSTOMREQUEST, Keep(Method));
        curl_easy_setopt(H, CURLOPT_HTTPHEADER, Headers);

        Code := curl_easy_perform(H);

        Status := 0;
        curl_easy_getinfo(H, CURLINFO_RESPONSE_CODE, @Status);
        if (Status = 0) and (Hop.Status > 0) and ConnectHidden then Status := Hop.Status;
        if Code <> CURLE_OK then
        begin
          if Hop.SinkError <> '' then
            S := Hop.SinkError
          else if ErrBuf[0] <> #0 then
            S := string(PAnsiChar(@ErrBuf[0]))
          else
            S := string(curl_easy_strerror(Code));
          X.ErrorMsg := S;
        end;
        if Status <= 0 then
        begin
          { No answer: DNS, connect, TLS (an untrusted certificate), proxy. }
          if X.ErrorMsg = '' then X.ErrorMsg := 'no answer';
          Exit;
        end;

        X.StatusCode := Status;
        SetLength(X.RespNames, Length(Hop.Names));
        SetLength(X.RespValues, Length(Hop.Values));
        for i := 0 to High(Hop.Names) do
        begin
          X.RespNames[i] := Hop.Names[i];
          X.RespValues[i] := Hop.Values[i];
          if SameText(Hop.Names[i], 'Content-Type') then
            X.RespContentType := LowerCase(Hop.Values[i]);
        end;
        if Code <> CURLE_OK then
        begin
          { An answer came, its body did not arrive whole. }
          X.ErrorBody := Hop.Kept;
          Result := True;
          Exit;
        end;

        if IsRedirect(Status) then
        begin
          RedirectURL := nil;
          curl_easy_getinfo(H, CURLINFO_REDIRECT_URL, @RedirectURL);
          if (RedirectURL <> nil) and (RedirectURL^ <> #0) then
          begin
            Inc(Hops);
            if Hops > CurlMaxRedirects then
            begin
              X.ErrorMsg := 'too many redirects';
              Exit;
            end;
            CurrentURL := string(RedirectURL);
            if Assigned(X.OnRedirect) then
            begin
              Allow := True;
              Reason := '';
              X.OnRedirect(CurrentURL, Allow, Reason);
              if not Allow then
              begin
                if Reason = '' then Reason := 'redirect refused';
                X.ErrorMsg := Reason;
                Exit;
              end;
            end;
            { 303, and 301/302 after a POST, become a GET without a body
              (as browsers and Indy do); 307 and 308 keep both. }
            if (Status = 303) or (((Status = 301) or (Status = 302)) and (Method = 'POST')) then
            begin
              Method := 'GET';
              SendBody := False;
            end;
            Continue;
          end;
        end;

        if (Status < 200) or (Status >= 300) then
        begin
          X.ErrorBody := Hop.Kept;
          { The status line, as Indy's EIdHTTPProtocolException has it. }
          X.ErrorMsg := Hop.StatusLine;
          if X.ErrorMsg = '' then X.ErrorMsg := Format('HTTP/1.1 %d', [Status]);
        end;
        Result := True;
        Exit;
      finally
        if Headers <> nil then curl_slist_free_all(Headers);
        Hop.Free;
      end;
    end;
  finally
    curl_easy_cleanup(H);
  end;
end;

initialization
  InitCriticalSection(GLock);

finalization
  DoneCriticalSection(GLock);

end.
