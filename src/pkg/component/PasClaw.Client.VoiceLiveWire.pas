(*
  PasClaw.Client.VoiceLiveWire - the live voice conversation's devices: its
  WebSocket, a connection on a thread of its own which the UI polls
  (TLiveLink), and the speaker the answer streams to (TLivePlayer).

  Which client carries it:
    ws://   PasClaw.Client.VoiceLive's own RFC 6455 framing over a plain
            TCP socket (Free Pascal's ssockets; Winsock on Windows): a
            stand-in, a gateway or a relay on the LAN. This is what make
            test-client-voice-live runs against a stand-in server.
    wss://  Windows' own WebSocket client (WinHTTP, Windows 8 and later),
            which does TLS and the system's proxy: Google's address.
            Elsewhere wss:// is refused with a reason, and the caller uses
            the normal voice conversation instead.

  The speaker: the answer comes as pieces of 16-bit PCM, each played right
  after the one before (Windows' waveOut, a buffer per piece, polled from
  the UI's timer like the microphone). Hush drops what is queued at once.
  Where there is no waveOut (off Windows, or no sound device) nothing is
  heard, but Busy still lasts as long as the audio would have played, so
  the conversation's phases are the same.

  Nothing here blocks the UI: Connect, the handshake and every Receive run
  on the link's thread; Send takes a lock and writes; Poll hands over what
  arrived. Finish closes the socket (a close frame, then the socket) and
  lets the thread end and free itself.
*)
unit PasClaw.Client.VoiceLiveWire;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

{$IFDEF MSWINDOWS}{$IFNDEF FPC}{$DEFINE LIVE_WIN}{$ENDIF}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Classes, SyncObjs, ssockets, Sockets{$ELSE}
  System.SysUtils, System.Classes, System.SyncObjs, System.Diagnostics{$ENDIF}
  {$IFDEF LIVE_WIN}, Winapi.Windows, Winapi.MMSystem{$ENDIF},
  PasClaw.Client.VoiceLive;

type
  (* One WebSocket connection, used by one reading thread and any number of
     senders (Send is locked by TLiveLink). *)
  TLiveWire = class
  public
    function Connect(const Url: string; out Err: string): Boolean; virtual; abstract;
    function SendText(const S: string): Boolean; virtual; abstract;
    { blocks until a whole text (or binary) message; False at a close or a
      failure, Why in words }
    function Receive(out Text: string; out Why: string): Boolean; virtual; abstract;
    { a close frame, without waiting for the answer }
    procedure Close(Code: Integer; const Reason: string); virtual; abstract;
    { from another thread: a Receive under way returns }
    procedure Abort; virtual; abstract;
  end;

  (* RFC 6455 over a byte stream: the handshake, masked frames out, frames
     in through TLiveWsReader, a ping answered with a pong. *)
  TLiveFramedWire = class(TLiveWire)
  private
    FReader: TLiveWsReader;
    FClosed: Boolean;
    FCloseSent: Boolean;
    FPending: TBytes;      { bytes read past the handshake's end }
    function SendFrame(Opcode: Integer; const Payload: TBytes): Boolean;
  protected
    function RawConnect(const Host: string; Port: Integer; out Err: string): Boolean; virtual; abstract;
    function RawSend(const B: TBytes): Boolean; virtual; abstract;
    { up to Max bytes into B; 0 at the end, -1 on a failure }
    function RawRecv(var B: TBytes; Max: Integer): Integer; virtual; abstract;
    procedure RawClose; virtual; abstract;
  public
    constructor Create;
    destructor Destroy; override;
    function Connect(const Url: string; out Err: string): Boolean; override;
    function SendText(const S: string): Boolean; override;
    function Receive(out Text: string; out Why: string): Boolean; override;
    procedure Close(Code: Integer; const Reason: string); override;
    procedure Abort; override;
  end;

  TLiveSocketWire = class(TLiveFramedWire)
  private
    {$IFDEF FPC}
    FSock: TInetSocket;
    {$ENDIF}
    {$IFDEF LIVE_WIN}
    FSock: NativeUInt;
    {$ENDIF}
  protected
    function RawConnect(const Host: string; Port: Integer; out Err: string): Boolean; override;
    function RawSend(const B: TBytes): Boolean; override;
    function RawRecv(var B: TBytes; Max: Integer): Integer; override;
    procedure RawClose; override;
  public
    destructor Destroy; override;
  end;

  TLiveLinkKind = (lkOpen, lkMessage, lkClosed);
  TLiveLinkEvent = record
    Kind: TLiveLinkKind;
    Text: string;          { the message, or why it closed }
  end;
  TLiveLinkEvents = array of TLiveLinkEvent;

  (* The connection on its own thread: connects, sends First (the setup
     message), then reads until the socket closes. The caller ends it with
     LiveRetire, never Free: a thread still connecting would hold the UI. *)
  TLiveLink = class(TThread)
  private
    FUrl, FFirst: string;
    FWire: TLiveWire;
    FLock: TCriticalSection;
    FEvents: TLiveLinkEvents;
    FOpen, FFinished: Boolean;
    procedure Add(Kind: TLiveLinkKind; const Text: string);
  protected
    procedure Execute; override;
  public
    constructor Create(const Url, First: string);
    destructor Destroy; override;
    { thread-safe; False when it is not open (yet, or any more) }
    function Send(const Text: string): Boolean;
    { what arrived since the last Poll }
    function Poll: TLiveLinkEvents;
    { close, and let the thread end }
    procedure Finish;
  end;

  (* The speaker. Play queues a piece; Busy until all of it has played;
     Hush stops at once. Call Tick now and then (it lets played buffers go). *)
  TLivePlayer = class
  private
    FRate: Integer;
    FUntil: UInt64;            { when the queued audio ends, by the clock }
    FNoDevice: Boolean;
    FDeviceErr: string;
    {$IFDEF LIVE_WIN}
    FWave: HWAVEOUT;
    FHdrs: TList;             { PWaveHdr, each with its buffer after it }
    procedure FreeDone(All: Boolean);
    {$ENDIF}
    procedure CloseDevice;
  public
    destructor Destroy; override;
    procedure Play(const Pcm: TBytes; Rate: Integer);
    procedure Hush;
    procedure Tick;
    function Busy: Boolean;
    { why nothing is heard ('' when the device opened) }
    property DeviceError: string read FDeviceErr;
  end;

(* Finish Link and set it to nil; it is freed by a later LiveReap once its
   thread has ended. *)
procedure LiveRetire(var Link: TLiveLink);
{ free the retired links whose threads have ended }
procedure LiveReap;

(* The wire for Url: the framed socket for ws://, Windows' client for
   wss:// (nil, with Err, where there is none). *)
function LiveNewWire(const Url: string; out Err: string): TLiveWire;

implementation

{ ---- TLiveFramedWire ---- }

constructor TLiveFramedWire.Create;
begin
  inherited Create;
  FReader := TLiveWsReader.Create;
end;

destructor TLiveFramedWire.Destroy;
begin
  FReader.Free;
  inherited;
end;

function NewMask: TBytes;
var
  I: Integer;
begin
  SetLength(Result, 4);
  for I := 0 to 3 do
    Result[I] := Byte(Random(256));
end;

function TLiveFramedWire.SendFrame(Opcode: Integer; const Payload: TBytes): Boolean;
begin
  Result := RawSend(LiveWsFrame(Opcode, Payload, NewMask));
end;

function TLiveFramedWire.Connect(const Url: string; out Err: string): Boolean;
var
  Secure: Boolean;
  Host, Resource, Key, Head: string;
  Port, N, I, Got, Ends: Integer;
  Buf, Acc: TBytes;
begin
  Result := False;
  Err := '';
  if not LiveParseWsUrl(Url, Secure, Host, Port, Resource) then
  begin
    Err := 'not a WebSocket address';
    Exit;
  end;
  if Secure then
  begin
    Err := 'this client has no TLS for wss:// addresses';
    Exit;
  end;
  if not RawConnect(Host, Port, Err) then
    Exit;
  Key := LiveWsNewKey;
  if not RawSend(LiveUtf8(LiveWsRequest(Host, Port, Secure, Resource, Key))) then
  begin
    Err := 'the WebSocket request could not be sent';
    RawClose;
    Exit;
  end;
  { the answer's head, up to the empty line; what follows it is frames }
  Acc := nil;
  Ends := -1;
  SetLength(Buf, 4096);
  while Ends < 0 do
  begin
    Got := RawRecv(Buf, Length(Buf));
    if Got <= 0 then
    begin
      Err := 'the server closed the connection before opening the WebSocket';
      RawClose;
      Exit;
    end;
    N := Length(Acc);
    SetLength(Acc, N + Got);
    Move(Buf[0], Acc[N], Got);
    for I := 3 to High(Acc) do
      if (Acc[I - 3] = 13) and (Acc[I - 2] = 10) and (Acc[I - 1] = 13) and (Acc[I] = 10) then
      begin
        Ends := I + 1;
        Break;
      end;
    if (Ends < 0) and (Length(Acc) > 65536) then
    begin
      Err := 'the server''s answer to the WebSocket request was too long';
      RawClose;
      Exit;
    end;
  end;
  SetLength(Buf, Ends);
  Move(Acc[0], Buf[0], Ends);
  Head := LiveText(Buf);
  if not LiveWsCheckAnswer(Head, Key, Err) then
  begin
    RawClose;
    Exit;
  end;
  if Length(Acc) > Ends then
  begin
    SetLength(FPending, Length(Acc) - Ends);
    Move(Acc[Ends], FPending[0], Length(FPending));
    FReader.Feed(FPending, Length(FPending));
  end;
  Result := True;
end;

function TLiveFramedWire.SendText(const S: string): Boolean;
begin
  if FClosed or FCloseSent then
    Exit(False);
  Result := SendFrame(WsText, LiveUtf8(S));
end;

function TLiveFramedWire.Receive(out Text: string; out Why: string): Boolean;
var
  F: TLiveWsFrame;
  Buf: TBytes;
  Got, Code: Integer;
  Reason: string;
begin
  Result := False;
  Text := '';
  Why := '';
  SetLength(Buf, 65536);
  while not FClosed do
  begin
    while FReader.Next(F) do
      case F.Opcode of
        WsText, WsBinary:
          begin
            Text := LiveText(F.Data);
            Exit(True);
          end;
        WsPing:
          SendFrame(WsPong, F.Data);
        WsClose:
          begin
            LiveWsCloseOf(F.Data, Code, Reason);
            if not FCloseSent then
            begin
              FCloseSent := True;
              SendFrame(WsClose, F.Data);
            end;
            FClosed := True;
            if Reason <> '' then
              Why := Reason
            else if Code <> 0 then
              Why := 'the connection closed, code ' + IntToStr(Code)
            else
              Why := 'the connection closed';
            RawClose;
            Exit;
          end;
      end;
    if FReader.Error <> '' then
    begin
      Why := FReader.Error;
      FClosed := True;
      RawClose;
      Exit;
    end;
    Got := RawRecv(Buf, Length(Buf));
    if Got <= 0 then
    begin
      FClosed := True;
      Why := 'the connection closed';
      Exit;
    end;
    FReader.Feed(Buf, Got);
  end;
  if Why = '' then
    Why := 'the connection closed';
end;

procedure TLiveFramedWire.Close(Code: Integer; const Reason: string);
begin
  if FClosed or FCloseSent then
    Exit;
  FCloseSent := True;
  SendFrame(WsClose, LiveWsClosePayload(Code, Reason));
end;

procedure TLiveFramedWire.Abort;
begin
  FClosed := True;
  RawClose;
end;

{ ---- TLiveSocketWire ---- }

destructor TLiveSocketWire.Destroy;
begin
  RawClose;
  {$IFDEF FPC}
  FreeAndNil(FSock);
  {$ENDIF}
  inherited;
end;

{$IFDEF FPC}
function TLiveSocketWire.RawConnect(const Host: string; Port: Integer; out Err: string): Boolean;
begin
  Err := '';
  try
    FSock := TInetSocket.Create(Host, Port);
    Result := True;
  except
    on E: Exception do
    begin
      FSock := nil;
      Err := 'could not connect to ' + Host + ':' + IntToStr(Port) + ' (' + E.Message + ')';
      Result := False;
    end;
  end;
end;

function TLiveSocketWire.RawSend(const B: TBytes): Boolean;
var
  Done, N: Integer;
begin
  Result := False;
  if (FSock = nil) or (Length(B) = 0) then
    Exit(FSock <> nil);
  Done := 0;
  try
    while Done < Length(B) do
    begin
      N := FSock.Write(B[Done], Length(B) - Done);
      if N <= 0 then
        Exit;
      Inc(Done, N);
    end;
    Result := True;
  except
    Result := False;
  end;
end;

function TLiveSocketWire.RawRecv(var B: TBytes; Max: Integer): Integer;
begin
  if FSock = nil then
    Exit(-1);
  try
    Result := FSock.Read(B[0], Max);
  except
    Result := -1;
  end;
end;

procedure TLiveSocketWire.RawClose;
var
  S: TInetSocket;
begin
  S := FSock;
  if S = nil then
    Exit;
  { a read under way on the other thread returns }
  fpShutdown(S.Handle, 2);
end;
{$ENDIF}

{$IFDEF LIVE_WIN}
(* Winsock, declared here rather than through Winapi.Winsock2 so that the
   types are the ones written below on Win32 and Win64 alike *)
type
  TLiveSockAddrIn = record
    sin_family: Word;
    sin_port: Word;
    sin_addr: LongWord;
    sin_zero: array[0..7] of Byte;
  end;
  PLiveHostEnt = ^TLiveHostEnt;
  TLiveHostEnt = record
    h_name: PAnsiChar;
    h_aliases: Pointer;
    h_addrtype: SmallInt;
    h_length: SmallInt;
    h_addr_list: ^PLongWord;
  end;

const
  WS2 = 'ws2_32.dll';
  LIVE_INVALID_SOCKET = NativeUInt(not NativeUInt(0));
  LIVE_INADDR_NONE = $FFFFFFFF;

function WSAStartup(wVersionRequired: Word; lpWSAData: Pointer): Integer; stdcall; external WS2;
function live_socket(af, typ, protocol: Integer): NativeUInt; stdcall; external WS2 name 'socket';
function live_connect(s: NativeUInt; name: Pointer; namelen: Integer): Integer; stdcall; external WS2 name 'connect';
function live_send(s: NativeUInt; buf: Pointer; len, flags: Integer): Integer; stdcall; external WS2 name 'send';
function live_recv(s: NativeUInt; buf: Pointer; len, flags: Integer): Integer; stdcall; external WS2 name 'recv';
function live_shutdown(s: NativeUInt; how: Integer): Integer; stdcall; external WS2 name 'shutdown';
function live_closesocket(s: NativeUInt): Integer; stdcall; external WS2 name 'closesocket';
function live_inet_addr(cp: PAnsiChar): LongWord; stdcall; external WS2 name 'inet_addr';
function live_gethostbyname(name: PAnsiChar): PLiveHostEnt; stdcall; external WS2 name 'gethostbyname';
function live_htons(hostshort: Word): Word; stdcall; external WS2 name 'htons';

var
  WsaUp: Boolean = False;

function TLiveSocketWire.RawConnect(const Host: string; Port: Integer; out Err: string): Boolean;
var
  Data: array[0..1023] of Byte;
  Addr: TLiveSockAddrIn;
  HostA: AnsiString;
  He: PLiveHostEnt;
  S: NativeUInt;
begin
  Result := False;
  Err := '';
  FSock := LIVE_INVALID_SOCKET;
  if not WsaUp then
  begin
    if WSAStartup($0202, @Data[0]) <> 0 then
    begin
      Err := 'Windows sockets could not start';
      Exit;
    end;
    WsaUp := True;
  end;
  HostA := AnsiString(Host);
  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := 2;     { AF_INET }
  Addr.sin_port := live_htons(Port);
  Addr.sin_addr := live_inet_addr(PAnsiChar(HostA));
  if Addr.sin_addr = LIVE_INADDR_NONE then
  begin
    He := live_gethostbyname(PAnsiChar(HostA));
    if (He = nil) or (He^.h_addr_list = nil) or (He^.h_addr_list^ = nil) then
    begin
      Err := 'could not find ' + Host;
      Exit;
    end;
    Addr.sin_addr := He^.h_addr_list^^;
  end;
  S := live_socket(2, 1, 6);     { AF_INET, SOCK_STREAM, IPPROTO_TCP }
  if S = LIVE_INVALID_SOCKET then
  begin
    Err := 'no socket could be made';
    Exit;
  end;
  if live_connect(S, @Addr, SizeOf(Addr)) <> 0 then
  begin
    live_closesocket(S);
    Err := 'could not connect to ' + Host + ':' + IntToStr(Port);
    Exit;
  end;
  FSock := S;
  Result := True;
end;

function TLiveSocketWire.RawSend(const B: TBytes): Boolean;
var
  Done, N: Integer;
begin
  Result := False;
  if FSock = LIVE_INVALID_SOCKET then
    Exit;
  Done := 0;
  while Done < Length(B) do
  begin
    N := live_send(FSock, @B[Done], Length(B) - Done, 0);
    if N <= 0 then
      Exit;
    Inc(Done, N);
  end;
  Result := True;
end;

function TLiveSocketWire.RawRecv(var B: TBytes; Max: Integer): Integer;
begin
  if FSock = LIVE_INVALID_SOCKET then
    Exit(-1);
  Result := live_recv(FSock, @B[0], Max, 0);
  if Result < 0 then
    Result := -1;
end;

procedure TLiveSocketWire.RawClose;
var
  S: NativeUInt;
begin
  S := FSock;
  if (S = LIVE_INVALID_SOCKET) or (S = 0) then
    Exit;
  FSock := LIVE_INVALID_SOCKET;
  live_shutdown(S, 2);     { SD_BOTH }
  live_closesocket(S);
end;
{$ENDIF}

{$IFNDEF FPC}{$IFNDEF LIVE_WIN}
function TLiveSocketWire.RawConnect(const Host: string; Port: Integer; out Err: string): Boolean;
begin
  Err := 'a live conversation needs Windows on this computer';
  Result := False;
end;

function TLiveSocketWire.RawSend(const B: TBytes): Boolean;
begin
  Result := False;
end;

function TLiveSocketWire.RawRecv(var B: TBytes; Max: Integer): Integer;
begin
  Result := -1;
end;

procedure TLiveSocketWire.RawClose;
begin
end;
{$ENDIF}{$ENDIF}

{ ---- Windows' own WebSocket client, for wss:// ---- }

{$IFDEF LIVE_WIN}
type
  HINTERNET = Pointer;

const
  WINHTTP_DLL = 'winhttp.dll';
  WINHTTP_ACCESS_TYPE_DEFAULT_PROXY = 0;
  WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY = 4;
  WINHTTP_FLAG_SECURE = $00800000;
  WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET = 114;
  WINHTTP_QUERY_STATUS_CODE = 19;
  WINHTTP_QUERY_FLAG_NUMBER = $20000000;
  WS_BINARY_MESSAGE = 0;
  WS_BINARY_FRAGMENT = 1;
  WS_UTF8_MESSAGE = 2;
  WS_UTF8_FRAGMENT = 3;
  WS_CLOSE = 4;

{$WARN SYMBOL_PLATFORM OFF}
function WinHttpOpen(pszAgentW: PWideChar; dwAccessType: DWORD; pszProxyW,
  pszProxyBypassW: PWideChar; dwFlags: DWORD): HINTERNET; stdcall; external WINHTTP_DLL delayed;
function WinHttpConnect(hSession: HINTERNET; pswzServerName: PWideChar;
  nServerPort: Word; dwReserved: DWORD): HINTERNET; stdcall; external WINHTTP_DLL delayed;
function WinHttpOpenRequest(hConnect: HINTERNET; pwszVerb, pwszObjectName, pwszVersion,
  pwszReferrer: PWideChar; ppwszAcceptTypes: Pointer; dwFlags: DWORD): HINTERNET; stdcall;
  external WINHTTP_DLL delayed;
function WinHttpSetOption(hInternet: HINTERNET; dwOption: DWORD; lpBuffer: Pointer;
  dwBufferLength: DWORD): BOOL; stdcall; external WINHTTP_DLL delayed;
function WinHttpSendRequest(hRequest: HINTERNET; lpszHeaders: PWideChar; dwHeadersLength: DWORD;
  lpOptional: Pointer; dwOptionalLength, dwTotalLength: DWORD; dwContext: NativeUInt): BOOL; stdcall;
  external WINHTTP_DLL delayed;
function WinHttpReceiveResponse(hRequest: HINTERNET; lpReserved: Pointer): BOOL; stdcall;
  external WINHTTP_DLL delayed;
function WinHttpQueryHeaders(hRequest: HINTERNET; dwInfoLevel: DWORD; pwszName: PWideChar;
  lpBuffer: Pointer; var lpdwBufferLength: DWORD; lpdwIndex: PDWORD): BOOL; stdcall;
  external WINHTTP_DLL delayed;
function WinHttpCloseHandle(hInternet: HINTERNET): BOOL; stdcall; external WINHTTP_DLL delayed;
function WinHttpWebSocketCompleteUpgrade(hRequest: HINTERNET; pContext: NativeUInt): HINTERNET;
  stdcall; external WINHTTP_DLL delayed;
function WinHttpWebSocketSend(hWebSocket: HINTERNET; eBufferType: DWORD; pvBuffer: Pointer;
  dwBufferLength: DWORD): DWORD; stdcall; external WINHTTP_DLL delayed;
function WinHttpWebSocketReceive(hWebSocket: HINTERNET; pvBuffer: Pointer; dwBufferLength: DWORD;
  out pdwBytesRead: DWORD; out peBufferType: DWORD): DWORD; stdcall; external WINHTTP_DLL delayed;
function WinHttpWebSocketShutdown(hWebSocket: HINTERNET; usStatus: Word; pvReason: Pointer;
  dwReasonLength: DWORD): DWORD; stdcall; external WINHTTP_DLL delayed;
function WinHttpWebSocketQueryCloseStatus(hWebSocket: HINTERNET; out pusStatus: Word;
  pvReason: Pointer; dwReasonLength: DWORD; out pdwReasonLengthConsumed: DWORD): DWORD; stdcall;
  external WINHTTP_DLL delayed;
{$WARN SYMBOL_PLATFORM ON}

type
  TLiveWinHttpWire = class(TLiveWire)
  private
    FSession, FConnect, FRequest, FSocket: HINTERNET;
    FClosed, FCloseSent: Boolean;
    procedure Release;
  public
    destructor Destroy; override;
    function Connect(const Url: string; out Err: string): Boolean; override;
    function SendText(const S: string): Boolean; override;
    function Receive(out Text: string; out Why: string): Boolean; override;
    procedure Close(Code: Integer; const Reason: string); override;
    procedure Abort; override;
  end;

destructor TLiveWinHttpWire.Destroy;
begin
  Release;
  inherited;
end;

procedure TLiveWinHttpWire.Release;
begin
  if FSocket <> nil then WinHttpCloseHandle(FSocket);
  if FRequest <> nil then WinHttpCloseHandle(FRequest);
  if FConnect <> nil then WinHttpCloseHandle(FConnect);
  if FSession <> nil then WinHttpCloseHandle(FSession);
  FSocket := nil;
  FRequest := nil;
  FConnect := nil;
  FSession := nil;
end;

function TLiveWinHttpWire.Connect(const Url: string; out Err: string): Boolean;
var
  Secure: Boolean;
  Host, Resource: string;
  Port: Integer;
  Flags, Status, Len: DWORD;
begin
  Result := False;
  Err := '';
  if not LiveParseWsUrl(Url, Secure, Host, Port, Resource) then
  begin
    Err := 'not a WebSocket address';
    Exit;
  end;
  try
    FSession := WinHttpOpen('PasClaw-Studio', WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, nil, nil, 0);
    if FSession = nil then
      FSession := WinHttpOpen('PasClaw-Studio', WINHTTP_ACCESS_TYPE_DEFAULT_PROXY, nil, nil, 0);
    if FSession = nil then
    begin
      Err := 'Windows'' HTTP client could not start (' + SysErrorMessage(GetLastError) + ')';
      Exit;
    end;
    FConnect := WinHttpConnect(FSession, PWideChar(Host), Port, 0);
    if FConnect = nil then
    begin
      Err := 'could not reach ' + Host + ' (' + SysErrorMessage(GetLastError) + ')';
      Exit;
    end;
    if Secure then Flags := WINHTTP_FLAG_SECURE else Flags := 0;
    FRequest := WinHttpOpenRequest(FConnect, 'GET', PWideChar(Resource), nil, nil, nil, Flags);
    if FRequest = nil then
    begin
      Err := 'the WebSocket request could not be made (' + SysErrorMessage(GetLastError) + ')';
      Exit;
    end;
    if not WinHttpSetOption(FRequest, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, nil, 0) then
    begin
      Err := 'this Windows has no WebSocket client (Windows 8 or later is needed)';
      Exit;
    end;
    if not WinHttpSendRequest(FRequest, nil, 0, nil, 0, 0, 0) or
       not WinHttpReceiveResponse(FRequest, nil) then
    begin
      Err := 'could not connect to ' + Host + ' (' + SysErrorMessage(GetLastError) + ')';
      Exit;
    end;
    Status := 0;
    Len := SizeOf(Status);
    WinHttpQueryHeaders(FRequest, WINHTTP_QUERY_STATUS_CODE or WINHTTP_QUERY_FLAG_NUMBER,
      nil, @Status, Len, nil);
    if Status <> 101 then
    begin
      Err := 'the server answered ' + IntToStr(Status) + ' instead of opening the WebSocket';
      Exit;
    end;
    FSocket := WinHttpWebSocketCompleteUpgrade(FRequest, 0);
    if FSocket = nil then
    begin
      Err := 'the WebSocket did not open (' + SysErrorMessage(GetLastError) + ')';
      Exit;
    end;
    WinHttpCloseHandle(FRequest);
    FRequest := nil;
    Result := True;
  except
    on E: Exception do
      Err := 'this Windows has no WebSocket client (' + E.Message + ')';
  end;
end;

function TLiveWinHttpWire.SendText(const S: string): Boolean;
var
  B: TBytes;
begin
  if (FSocket = nil) or FClosed or FCloseSent then
    Exit(False);
  B := LiveUtf8(S);
  if Length(B) = 0 then
    Exit(True);
  Result := WinHttpWebSocketSend(FSocket, WS_UTF8_MESSAGE, @B[0], Length(B)) = 0;
end;

function TLiveWinHttpWire.Receive(out Text: string; out Why: string): Boolean;
var
  Buf, Acc: TBytes;
  Got, Kind, Rc, Used: DWORD;
  N: Integer;
  Code: Word;
  Reason: array[0..127] of Byte;
  RB: TBytes;
begin
  Result := False;
  Text := '';
  Why := '';
  if FSocket = nil then
  begin
    Why := 'the connection closed';
    Exit;
  end;
  SetLength(Buf, 65536);
  Acc := nil;
  while not FClosed do
  begin
    Got := 0;
    Kind := 0;
    Rc := WinHttpWebSocketReceive(FSocket, @Buf[0], Length(Buf), Got, Kind);
    if Rc <> 0 then
    begin
      FClosed := True;
      Why := 'the connection failed (' + SysErrorMessage(Rc) + ')';
      Exit;
    end;
    if Kind = WS_CLOSE then
    begin
      FClosed := True;
      Code := 0;
      Used := 0;
      if WinHttpWebSocketQueryCloseStatus(FSocket, Code, @Reason[0], SizeOf(Reason), Used) = 0 then
      begin
        SetLength(RB, Used);
        if Used > 0 then
          Move(Reason[0], RB[0], Used);
        Why := LiveText(RB);
      end;
      if Why = '' then
      begin
        if Code <> 0 then
          Why := 'the connection closed, code ' + IntToStr(Code)
        else
          Why := 'the connection closed';
      end;
      Exit;
    end;
    N := Length(Acc);
    SetLength(Acc, N + Integer(Got));
    if Got > 0 then
      Move(Buf[0], Acc[N], Got);
    if (Kind = WS_UTF8_MESSAGE) or (Kind = WS_BINARY_MESSAGE) then
    begin
      Text := LiveText(Acc);
      Exit(True);
    end;
  end;
  if Why = '' then
    Why := 'the connection closed';
end;

procedure TLiveWinHttpWire.Close(Code: Integer; const Reason: string);
var
  R: TBytes;
begin
  if (FSocket = nil) or FClosed or FCloseSent then
    Exit;
  FCloseSent := True;
  R := LiveUtf8(Reason);
  if Length(R) > 0 then
    WinHttpWebSocketShutdown(FSocket, Code, @R[0], Length(R))
  else
    WinHttpWebSocketShutdown(FSocket, Code, nil, 0);
end;

procedure TLiveWinHttpWire.Abort;
var
  S: HINTERNET;
begin
  FClosed := True;
  S := FSocket;
  FSocket := nil;
  { a receive under way returns with an error }
  if S <> nil then
    WinHttpCloseHandle(S);
end;
{$ENDIF}

function LiveNewWire(const Url: string; out Err: string): TLiveWire;
var
  Secure: Boolean;
  Host, Resource: string;
  Port: Integer;
begin
  Result := nil;
  Err := '';
  if not LiveParseWsUrl(Url, Secure, Host, Port, Resource) then
  begin
    Err := 'the gateway gave an address that is not a WebSocket: ' + Url;
    Exit;
  end;
  if Secure then
  begin
    {$IFDEF LIVE_WIN}
    Result := TLiveWinHttpWire.Create;
    {$ELSE}
    Err := 'a live conversation over wss:// needs Windows on this computer';
    {$ENDIF}
    Exit;
  end;
  Result := TLiveSocketWire.Create;
end;

{ ---- TLiveLink ---- }

constructor TLiveLink.Create(const Url, First: string);
begin
  FUrl := Url;
  FFirst := First;
  FLock := TCriticalSection.Create;
  inherited Create(False);
end;

destructor TLiveLink.Destroy;
begin
  FWire.Free;
  FLock.Free;
  inherited;
end;

procedure TLiveLink.Add(Kind: TLiveLinkKind; const Text: string);
var
  N: Integer;
begin
  FLock.Acquire;
  try
    if FFinished then
      Exit;
    N := Length(FEvents);
    SetLength(FEvents, N + 1);
    FEvents[N].Kind := Kind;
    FEvents[N].Text := Text;
  finally
    FLock.Release;
  end;
end;

procedure TLiveLink.Execute;
var
  W: TLiveWire;
  Err, Text, Why: string;
begin
  W := LiveNewWire(FUrl, Err);
  if W = nil then
  begin
    Add(lkClosed, Err);
    Exit;
  end;
  FLock.Acquire;
  FWire := W;
  FLock.Release;
  try
    if not W.Connect(FUrl, Err) then
    begin
      Add(lkClosed, Err);
      Exit;
    end;
    FLock.Acquire;
    try
      if FFinished then
      begin
        W.Close(1000, 'done');
        Exit;
      end;
      FOpen := True;
      if FFirst <> '' then
        W.SendText(FFirst);
    finally
      FLock.Release;
    end;
    Add(lkOpen, '');
    while not Terminated do
    begin
      if not W.Receive(Text, Why) then
      begin
        Add(lkClosed, Why);
        Break;
      end;
      Add(lkMessage, Text);
    end;
  except
    on E: Exception do
      Add(lkClosed, E.Message);
  end;
  FLock.Acquire;
  FOpen := False;
  FLock.Release;
end;

function TLiveLink.Send(const Text: string): Boolean;
begin
  Result := False;
  FLock.Acquire;
  try
    if FOpen and not FFinished and (FWire <> nil) then
      Result := FWire.SendText(Text);
  finally
    FLock.Release;
  end;
end;

function TLiveLink.Poll: TLiveLinkEvents;
begin
  FLock.Acquire;
  try
    Result := FEvents;
    FEvents := nil;
  finally
    FLock.Release;
  end;
end;

procedure TLiveLink.Finish;
begin
  FLock.Acquire;
  try
    FFinished := True;
    FEvents := nil;
    if FWire <> nil then
    begin
      if FOpen then
        FWire.Close(1000, 'done');
      FWire.Abort;
    end;
  finally
    FLock.Release;
  end;
  Terminate;
end;

{ ---- TLivePlayer ---- }

function Ticks: UInt64;
begin
  {$IFDEF FPC}
  Result := GetTickCount64;
  {$ELSE}
  { milliseconds from the high-resolution counter (Delphi's TStopwatch) }
  Result := UInt64(TStopwatch.GetTimeStamp div (TStopwatch.Frequency div 1000));
  {$ENDIF}
end;

destructor TLivePlayer.Destroy;
begin
  CloseDevice;
  inherited;
end;

procedure TLivePlayer.CloseDevice;
begin
  {$IFDEF LIVE_WIN}
  if FWave <> 0 then
  begin
    waveOutReset(FWave);
    FreeDone(True);
    waveOutClose(FWave);
    FWave := 0;
  end;
  FreeAndNil(FHdrs);
  {$ENDIF}
  FRate := 0;
end;

{$IFDEF LIVE_WIN}
procedure TLivePlayer.FreeDone(All: Boolean);
var
  I: Integer;
  H: PWaveHdr;
begin
  if FHdrs = nil then
    Exit;
  for I := FHdrs.Count - 1 downto 0 do
  begin
    H := PWaveHdr(FHdrs[I]);
    if All or ((H^.dwFlags and WHDR_DONE) <> 0) then
    begin
      waveOutUnprepareHeader(FWave, H, SizeOf(TWaveHdr));
      FreeMem(H);
      FHdrs.Delete(I);
    end;
  end;
end;
{$ENDIF}

procedure TLivePlayer.Play(const Pcm: TBytes; Rate: Integer);
var
  Now: UInt64;
  {$IFDEF LIVE_WIN}
  Fmt: TWaveFormatEx;
  H: PWaveHdr;
  R: MMRESULT;
  {$ENDIF}
begin
  if (Length(Pcm) < 2) or (Rate <= 0) then
    Exit;
  Now := Ticks;
  if FUntil < Now then
    FUntil := Now;
  Inc(FUntil, LivePcmMs(Pcm, Rate));
  {$IFDEF LIVE_WIN}
  if (FWave <> 0) and (Rate <> FRate) then
    CloseDevice;
  if (FWave = 0) and not FNoDevice then
  begin
    FillChar(Fmt, SizeOf(Fmt), 0);
    Fmt.wFormatTag := WAVE_FORMAT_PCM;
    Fmt.nChannels := 1;
    Fmt.nSamplesPerSec := Rate;
    Fmt.wBitsPerSample := 16;
    Fmt.nBlockAlign := 2;
    Fmt.nAvgBytesPerSec := Rate * 2;
    R := waveOutOpen(@FWave, WAVE_MAPPER, @Fmt, 0, 0, CALLBACK_NULL);
    if R <> MMSYSERR_NOERROR then
    begin
      FWave := 0;
      FNoDevice := True;
      FDeviceErr := 'the speaker would not open (' + IntToStr(Integer(R)) + ')';
    end
    else
    begin
      FRate := Rate;
      FHdrs := TList.Create;
    end;
  end;
  if FWave = 0 then
    Exit;
  FreeDone(False);
  { the header, then the samples, in one block }
  H := AllocMem(SizeOf(TWaveHdr) + Length(Pcm));
  Move(Pcm[0], PByte(H)[SizeOf(TWaveHdr)], Length(Pcm));
  H^.lpData := PAnsiChar(PByte(H) + SizeOf(TWaveHdr));
  H^.dwBufferLength := Length(Pcm);
  if waveOutPrepareHeader(FWave, H, SizeOf(TWaveHdr)) <> MMSYSERR_NOERROR then
  begin
    FreeMem(H);
    Exit;
  end;
  if waveOutWrite(FWave, H, SizeOf(TWaveHdr)) <> MMSYSERR_NOERROR then
  begin
    waveOutUnprepareHeader(FWave, H, SizeOf(TWaveHdr));
    FreeMem(H);
    Exit;
  end;
  FHdrs.Add(H);
  {$ELSE}
  FNoDevice := True;
  FDeviceErr := 'this computer has no speaker output for a live conversation';
  {$ENDIF}
end;

procedure TLivePlayer.Hush;
begin
  FUntil := 0;
  {$IFDEF LIVE_WIN}
  if FWave <> 0 then
  begin
    waveOutReset(FWave);
    FreeDone(True);
  end;
  {$ENDIF}
end;

procedure TLivePlayer.Tick;
begin
  {$IFDEF LIVE_WIN}
  if FWave <> 0 then
    FreeDone(False);
  {$ENDIF}
end;

function TLivePlayer.Busy: Boolean;
begin
  {$IFDEF LIVE_WIN}
  if FWave <> 0 then
  begin
    FreeDone(False);
    Exit(FHdrs.Count > 0);
  end;
  {$ENDIF}
  Result := Ticks < FUntil;
end;

var
  Retired: TList = nil;

procedure LiveRetire(var Link: TLiveLink);
begin
  if Link = nil then
    Exit;
  Link.Finish;
  if Retired = nil then
    Retired := TList.Create;
  Retired.Add(Link);
  Link := nil;
  LiveReap;
end;

procedure LiveReap;
var
  I: Integer;
  L: TLiveLink;
begin
  if Retired = nil then
    Exit;
  for I := Retired.Count - 1 downto 0 do
  begin
    L := TLiveLink(Retired[I]);
    if L.Finished then
    begin
      Retired.Delete(I);
      L.Free;
    end;
  end;
end;

initialization

finalization
  (* a link still connecting when the program ends is left to the process's
     end rather than waited for *)
  FreeAndNil(Retired);
end.
