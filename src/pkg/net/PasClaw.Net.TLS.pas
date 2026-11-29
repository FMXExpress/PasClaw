(*
  PasClaw.Net.TLS - which TLS backend https uses, on Linux (FPC builds).

  The vendored Indy's TLS handler (TIdSSLIOHandlerSocketOpenSSL) speaks
  to OpenSSL 1.0.2 and earlier only, and current Linux distributions ship
  OpenSSL 3. So at the first https use in a process, once for the whole
  process, PasClaw picks the first of these that loads:

    openssl3   the system's OpenSSL 3 or 4, through TaurusTLS
               (TTaurusTLSIOHandlerSocket, an Indy add-on);
    openssl10  an OpenSSL 1.0.2 pair next to the binary or in
               $PASCLAW_OPENSSL_DIR, through Indy's own handler -- what the
               release archives and `make openssl-1.0` provide;
    curl       the system's libcurl (libcurl.so.4, opened with dlopen), for
               everything that goes through PasClaw.Providers.HTTP.

  PASCLAW_TLS names the ones to try and their order: a comma-separated
  list of openssl3, openssl10 and curl (default "openssl3,openssl10,curl").
  When none loads, https fails with TLSHelpMessage, which says what each
  one answered and how to get any of them.

  Indy's own connections -- the relay worker, `agent --attach`'s client,
  the email channel's SMTP/IMAP and the mail suite's IMAP -- cannot go
  through libcurl. They take NewTLSClientIOHandler: the first of openssl3
  and openssl10 in that list that loads; when neither does, they fail with
  the help message.

  Certificates: on openssl3 and curl the server's certificate is checked
  against the system's CA store (OpenSSL's default verify paths; libcurl's
  default), and its host name with it; PASCLAW_CA_FILE or SSL_CERT_FILE
  names a PEM file to trust instead; PASCLAW_TLS_INSECURE=1 turns the
  checks off (as does a PASCLAW_C2W build given no CA file: its proxy
  re-signs every site). The openssl10 path keeps Indy's behaviour, which
  does not check the certificate. TLS 1.2 and 1.3 on openssl3 and curl; 1.2 on
  openssl10, as before.

  Only {$IF DEFINED(FPC) AND DEFINED(LINUX)} code uses this unit: Windows,
  macOS, Delphi (Linux64 included), DOS, XP and FreePascalOS builds keep
  Indy's handler and never see TaurusTLS or libcurl.
*)
unit PasClaw.Net.TLS;

{$MODE DELPHI}
{$H+}

interface

uses
  SysUtils, Classes, IdSSL;

type
  TTLSBackend = (tlsNone, tlsOpenSSL3, tlsOpenSSL10, tlsCurl);
  TTLSBackendSet = set of TTLSBackend;

  { Raised by the handler NewTLSClientIOHandler gives when no backend Indy
    can use loads; the message is TLSHelpMessage. }
  ETLSUnavailable = class(Exception);

{ The backend https uses in this process; chosen on the first call. }
function TLSBackend: TTLSBackend;

{ 'openssl3', 'openssl10', 'curl' or 'none'. }
function TLSBackendName(B: TTLSBackend): string;

{ One line: the backend in use and its library's version, or 'none'. }
function TLSBackendDescription: string;

{ True when some backend loads; otherwise ErrMsg is TLSHelpMessage. The
  onboarding precheck and PasClaw.Providers.HTTP.EnsureOpenSSL. }
function TLSAvailable(out ErrMsg: string): Boolean;

{ What each backend tried answered, and how to get one. }
function TLSHelpMessage: string;

{ What the backends that failed answered, on one line ('' when none did). }
function TLSFailures: string;

{ The backend Indy's own connections use (never tlsCurl). }
function TLSIndyBackend: TTLSBackend;

{ An Indy client TLS handler owned by AOwner: TaurusTLS on OpenSSL 3/4,
  or Indy's own on OpenSSL 1.0.2. When neither loads, ErrMsg is the help
  message and the handler returned fails with it (ETLSUnavailable) as
  soon as TLS is started, so a caller that goes ahead still reports why. }
function NewTLSClientIOHandler(AOwner: TComponent; out ErrMsg: string): TIdSSLIOHandlerSocketBase;

{ The PEM file to trust instead of the system's CA store (PASCLAW_CA_FILE,
  else SSL_CERT_FILE), or ''. }
function TLSCAFile: string;

{ PASCLAW_TLS_INSECURE=1 (or true / yes): no certificate checks. }
function TLSInsecure: Boolean;

implementation

uses
  dynlibs, dl,
  IdGlobal, IdSSLOpenSSL, IdSSLOpenSSLHeaders,
  TaurusTLS, TaurusTLSLoader,
  PasClaw.Net.Curl;

const
  DefaultOrder = 'openssl3,openssl10,curl';

var
  GLock: TRTLCriticalSection;
  GDecided: Boolean = False;
  GBackend: TTLSBackend = tlsNone;
  GIndyDecided: Boolean = False;
  GIndyBackend: TTLSBackend = tlsNone;
  GOrder: TStringList = nil;
  { The names in PASCLAW_TLS that are no backend: 'name: why'. }
  GUnknown: TStringList = nil;
  GTried: array[TTLSBackend] of Boolean;
  GLoaded: array[TTLSBackend] of Boolean;
  GReason: array[TTLSBackend] of string;
  GVersion: array[TTLSBackend] of string;

function TLSBackendName(B: TTLSBackend): string;
begin
  case B of
    tlsOpenSSL3:  Result := 'openssl3';
    tlsOpenSSL10: Result := 'openssl10';
    tlsCurl:      Result := 'curl';
  else
    Result := 'none';
  end;
end;

function BackendOfName(const Name: string; out B: TTLSBackend): Boolean;
begin
  Result := True;
  if Name = 'openssl3' then B := tlsOpenSSL3
  else if Name = 'openssl10' then B := tlsOpenSSL10
  else if Name = 'curl' then B := tlsCurl
  else
  begin
    B := tlsNone;
    Result := False;
  end;
end;

function EnvFlag(const Name: string): Boolean;
var
  V: string;
begin
  V := LowerCase(Trim(GetEnvironmentVariable(Name)));
  Result := (V = '1') or (V = 'true') or (V = 'yes');
end;

function TLSCAFile: string;
begin
  Result := GetEnvironmentVariable('PASCLAW_CA_FILE');
  if Result = '' then Result := GetEnvironmentVariable('SSL_CERT_FILE');
end;

function TLSInsecure: Boolean;
begin
  Result := EnvFlag('PASCLAW_TLS_INSECURE');
  {$IFDEF PASCLAW_C2W}
  { The in-browser build (docs/c2w.md): c2w-net-proxy answers https itself
    with certificates of its own, which Indy's handler never checked. Off
    unless a CA file names what to trust. }
  if TLSCAFile = '' then Result := True;
  {$ENDIF}
end;

{ ---- the three backends; each is tried once per process ---- }

{ The system's libcrypto.so.4 or .3, where the dynamic loader finds it,
  handed to TaurusTLS by directory. TaurusTLS's own search starts with the
  unversioned libcrypto.so, which next to a release binary (RPATH $ORIGIN)
  is the bundled 1.0.2 it refuses; naming the system's directory keeps it
  from stopping there. }
function TryOpenSSL3(out Reason, Version: string): Boolean;
const
  Suffixes: array[0..1] of string = ('.4', '.3');
var
  H: TLibHandle;
  Map: plink_map;
  Dir: string;
  L: IOpenSSLLoader;
  i: Integer;
begin
  Result := False;
  Reason := '';
  Version := '';
  for i := Low(Suffixes) to High(Suffixes) do
  begin
    H := LoadLibrary('libcrypto.so' + Suffixes[i]);
    if H = NilHandle then Continue;
    try
      Dir := '';
      Map := nil;
      if (dlinfo(Pointer(H), RTLD_DI_LINKMAP, @Map) = 0) and (Map <> nil) and
         (Map^.l_name <> nil) then
        Dir := ExtractFilePath(string(Map^.l_name));
      L := GetOpenSSLLoader;
      L.OpenSSLPath := Dir;
      L.SSLLibVersions := Suffixes[i];
      try
        Result := L.Load;
        if not Result then
          Reason := Trim(StringReplace(L.FailedToLoad.Text, sLineBreak, '; ', [rfReplaceAll]));
      except
        on E: Exception do
        begin
          Result := False;
          Reason := E.Message;
        end;
      end;
      if Result then
      begin
        Version := L.Version;
        if L.OpenSSLPath <> '' then
          Version := Version + ', ' + ExcludeTrailingPathDelimiter(L.OpenSSLPath);
        Exit;
      end;
      { Clear the failure so the next suffix may try. }
      try
        L.Unload;
      except
      end;
      if Reason = '' then Reason := 'libcrypto.so' + Suffixes[i] + ' did not load';
    finally
      UnloadLibrary(H);
    end;
  end;
  if Reason = '' then
    Reason := 'no libcrypto.so.3 or libcrypto.so.4 found';
end;

{ Exactly what PasClaw has always done for Indy's handler: point it at
  $PASCLAW_OPENSSL_DIR, else the binary's own directory, and load. }
function TryOpenSSL10(out Reason, Version: string): Boolean;
var
  CustomDir: string;
begin
  Reason := '';
  Version := '';
  CustomDir := GetEnvironmentVariable('PASCLAW_OPENSSL_DIR');
  if CustomDir = '' then
    CustomDir := ExtractFilePath(ParamStr(0));
  { Qualified: TaurusTLS has deprecated look-alikes of these names. }
  if (CustomDir <> '') and DirectoryExists(CustomDir) then
    IdSSLOpenSSLHeaders.IdOpenSSLSetLibPath(CustomDir);
  Result := IdSSLOpenSSL.LoadOpenSSLLibrary;
  if Result then
    Version := IdSSLOpenSSL.OpenSSLVersion
  else
  begin
    Reason := Trim(IdSSLOpenSSLHeaders.WhichFailedToLoad);
    if Pos('Unsupported SSL Library version', Reason) > 0 then
      Reason := Reason + ' (Indy''s own handler takes 1.0.2 and earlier only)';
    if Reason = '' then Reason := 'libssl.so / libcrypto.so 1.0.2 not found';
    Reason := Reason + ' [looked in ' + CustomDir + ']';
  end;
end;

function TryCurl(out Reason, Version: string): Boolean;
begin
  Result := CurlLoad(Reason);
  if Result then Version := CurlVersion else Version := '';
end;

{ Caller holds GLock. }
function Attempt(B: TTLSBackend): Boolean;
var
  R, V: string;
begin
  if not GTried[B] then
  begin
    case B of
      tlsOpenSSL3:  GLoaded[B] := TryOpenSSL3(R, V);
      tlsOpenSSL10: GLoaded[B] := TryOpenSSL10(R, V);
      tlsCurl:      GLoaded[B] := TryCurl(R, V);
    else
      GLoaded[B] := False;
    end;
    GTried[B] := True;
    GReason[B] := R;
    GVersion[B] := V;
  end;
  Result := GLoaded[B];
end;

{ Caller holds GLock. }
procedure ReadOrder;
var
  Raw, Name: string;
  Parts: TStringList;
  B: TTLSBackend;
  i: Integer;
begin
  Raw := Trim(GetEnvironmentVariable('PASCLAW_TLS'));
  if Raw = '' then Raw := DefaultOrder;
  Parts := TStringList.Create;
  try
    Parts.StrictDelimiter := True;
    Parts.Delimiter := ',';
    Parts.DelimitedText := Raw;
    for i := 0 to Parts.Count - 1 do
    begin
      Name := LowerCase(Trim(Parts[i]));
      if Name = '' then Continue;
      if BackendOfName(Name, B) then
      begin
        if GOrder.IndexOf(Name) < 0 then GOrder.Add(Name);
      end
      else
        GUnknown.Add(Name + ': not a TLS backend (PASCLAW_TLS takes openssl3, openssl10, curl)');
    end;
  finally
    Parts.Free;
  end;
end;

procedure Decide;
var
  i: Integer;
  B: TTLSBackend;
begin
  { Always under the lock: it is one uncontended lock per request, and
    no reader can see GDecided before GBackend. }
  EnterCriticalSection(GLock);
  try
    if GDecided then Exit;
    ReadOrder;
    GBackend := tlsNone;
    for i := 0 to GOrder.Count - 1 do
      if BackendOfName(GOrder[i], B) and Attempt(B) then
      begin
        GBackend := B;
        Break;
      end;
    GDecided := True;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

{ The backend Indy's own connections use: the process's when Indy can use
  it, else the first of openssl3 / openssl10 in the order that loads. }
function TLSIndyBackend: TTLSBackend;
var
  i: Integer;
  B: TTLSBackend;
begin
  Decide;
  EnterCriticalSection(GLock);
  try
    if not GIndyDecided then
    begin
      GIndyBackend := tlsNone;
      if GBackend in [tlsOpenSSL3, tlsOpenSSL10] then
        GIndyBackend := GBackend
      else
        for i := 0 to GOrder.Count - 1 do
          if BackendOfName(GOrder[i], B) and (B <> tlsCurl) and Attempt(B) then
          begin
            GIndyBackend := B;
            Break;
          end;
      GIndyDecided := True;
    end;
    Result := GIndyBackend;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

function TLSBackend: TTLSBackend;
begin
  Decide;
  EnterCriticalSection(GLock);
  try
    Result := GBackend;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

function TLSBackendDescription: string;
var
  B: TTLSBackend;
begin
  B := TLSBackend;
  Result := TLSBackendName(B);
  if (B <> tlsNone) and (GVersion[B] <> '') then
    Result := Result + ' (' + GVersion[B] + ')';
end;

{ What each of Backends answered, one '  name: reason' line each (a
  backend PASCLAW_TLS leaves out says so), then the unknown names. }
function ReasonLines(Backends: TTLSBackendSet): string;
var
  B: TTLSBackend;
  i: Integer;
begin
  Decide;
  Result := '';
  EnterCriticalSection(GLock);
  try
    for B := tlsOpenSSL3 to tlsCurl do
      if (B in Backends) and not GLoaded[B] then
      begin
        Result := Result + '  ' + TLSBackendName(B) + ': ';
        if GTried[B] then
          Result := Result + GReason[B] + sLineBreak
        else
          Result := Result + 'not tried (not in PASCLAW_TLS)' + sLineBreak;
      end;
    for i := 0 to GUnknown.Count - 1 do
      Result := Result + '  ' + GUnknown[i] + sLineBreak;
  finally
    LeaveCriticalSection(GLock);
  end;
end;

const
  FixOpenSSL3 =
    '  - OpenSSL 3 (or 4) from your distribution: libssl3 on Debian and' + sLineBreak +
    '    Ubuntu, openssl-libs on Fedora and RHEL, openssl on Arch and Alpine' + sLineBreak +
    '    (most systems have it already);' + sLineBreak;
  FixCurl =
    '  - libcurl: libcurl4 on Debian and Ubuntu, libcurl on Fedora, curl on Arch;' + sLineBreak;
  FixOpenSSL10 =
    '  - OpenSSL 1.0.2 next to the pasclaw binary (libssl.so.1.0.2 and' + sLineBreak +
    '    libcrypto.so.1.0.2, with libssl.so / libcrypto.so links to them, as the' + sLineBreak +
    '    release archives ship them; `make openssl-1.0` fetches them into the' + sLineBreak +
    '    build directory), or in a directory named by PASCLAW_OPENSSL_DIR.' + sLineBreak;
  OrderNote =
    'PASCLAW_TLS picks and orders them (default openssl3,openssl10,curl).';

function TLSHelpMessage: string;
begin
  Result :=
    'HTTPS needs a TLS library and none of the ones tried could be loaded:' + sLineBreak +
    ReasonLines([tlsOpenSSL3, tlsOpenSSL10, tlsCurl]) +
    'Any one of these fixes it:' + sLineBreak +
    FixOpenSSL3 + FixCurl + FixOpenSSL10 + OrderNote;
end;

{ Indy's own connections when only libcurl loaded. }
function IndyHelpMessage: string;
begin
  Result :=
    'This connection is Indy''s own (the relay worker, agent --attach, email)' + sLineBreak +
    'and cannot go through libcurl, the TLS backend that loaded; it needs OpenSSL:' + sLineBreak +
    ReasonLines([tlsOpenSSL3, tlsOpenSSL10]) +
    'Either of these fixes it:' + sLineBreak +
    FixOpenSSL3 + FixOpenSSL10 + OrderNote;
end;

function TLSFailures: string;
begin
  Result := Trim(StringReplace(ReasonLines([tlsOpenSSL3, tlsOpenSSL10, tlsCurl]),
                               sLineBreak + '  ', '; ', [rfReplaceAll]));
end;

function TLSAvailable(out ErrMsg: string): Boolean;
begin
  Result := TLSBackend <> tlsNone;
  if Result then ErrMsg := '' else ErrMsg := TLSHelpMessage;
end;

{ ---- the handler Indy's connections get when no backend loads ---- }

type
  TTLSUnavailableIOHandler = class(TIdSSLIOHandlerSocketBase)
  protected
    FMessage: string;
    function RecvEnc(var ABuffer: TIdBytes): Integer; override;
    function SendEnc(const ABuffer: TIdBytes; const AOffset, ALength: Integer): Integer; override;
    procedure ConnectClient; override;
    procedure SetPassThrough(const AValue: Boolean); override;
  public
    function Clone: TIdSSLIOHandlerSocketBase; override;
    procedure StartSSL; override;
  end;

function TTLSUnavailableIOHandler.RecvEnc(var ABuffer: TIdBytes): Integer;
begin
  Result := 0;
  raise ETLSUnavailable.Create(FMessage);
end;

function TTLSUnavailableIOHandler.SendEnc(const ABuffer: TIdBytes; const AOffset, ALength: Integer): Integer;
begin
  Result := 0;
  raise ETLSUnavailable.Create(FMessage);
end;

procedure TTLSUnavailableIOHandler.ConnectClient;
begin
  if not PassThrough then
    raise ETLSUnavailable.Create(FMessage);
  inherited ConnectClient;
end;

procedure TTLSUnavailableIOHandler.SetPassThrough(const AValue: Boolean);
begin
  if (not AValue) and Connected then
    raise ETLSUnavailable.Create(FMessage);
  inherited SetPassThrough(AValue);
end;

function TTLSUnavailableIOHandler.Clone: TIdSSLIOHandlerSocketBase;
begin
  Result := TTLSUnavailableIOHandler.Create(nil);
  TTLSUnavailableIOHandler(Result).FMessage := FMessage;
end;

procedure TTLSUnavailableIOHandler.StartSSL;
begin
  raise ETLSUnavailable.Create(FMessage);
end;

function NewTLSClientIOHandler(AOwner: TComponent; out ErrMsg: string): TIdSSLIOHandlerSocketBase;
var
  Taurus: TTaurusTLSIOHandlerSocket;
  Classic: TIdSSLIOHandlerSocketOpenSSL;
  Stub: TTLSUnavailableIOHandler;
  CA: string;
begin
  ErrMsg := '';
  case TLSIndyBackend of
    tlsOpenSSL3:
      begin
        Taurus := TTaurusTLSIOHandlerSocket.Create(AOwner);
        Taurus.SSLOptions.Mode := sslmClient;
        Taurus.SSLOptions.MinTLSVersion := TLSv1_2;
        if TLSInsecure then
        begin
          Taurus.SSLOptions.VerifyMode := [];
          Taurus.SSLOptions.VerifyHostname := False;
        end
        else
        begin
          { The chain against the trust store, and the host name with it
            (SSL_set1_host), both in the handshake. }
          Taurus.SSLOptions.VerifyMode := [sslvrfPeer];
          Taurus.SSLOptions.VerifyHostname := True;
          CA := TLSCAFile;
          if CA <> '' then
          begin
            Taurus.SSLOptions.UseSystemRootCACertificateStore := False;
            Taurus.ClientCert.RootKey := CA;
          end;
        end;
        Result := Taurus;
      end;
    tlsOpenSSL10:
      begin
        Classic := TIdSSLIOHandlerSocketOpenSSL.Create(AOwner);
        Classic.SSLOptions.Method      := sslvTLSv1_2;
        Classic.SSLOptions.SSLVersions := [sslvTLSv1_2];
        Result := Classic;
      end;
  else
    if TLSBackend = tlsCurl then
      ErrMsg := IndyHelpMessage
    else
      ErrMsg := TLSHelpMessage;
    Stub := TTLSUnavailableIOHandler.Create(AOwner);
    Stub.FMessage := ErrMsg;
    Result := Stub;
  end;
end;

initialization
  InitCriticalSection(GLock);
  GOrder := TStringList.Create;
  GUnknown := TStringList.Create;

finalization
  FreeAndNil(GUnknown);
  FreeAndNil(GOrder);
  DoneCriticalSection(GLock);

end.
