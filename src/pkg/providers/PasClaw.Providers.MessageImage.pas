(*
  PasClaw.Providers.MessageImage - a picture a person attached to a user
  message, for the model.

  The gateway's OpenAI-shaped routes take pictures as content parts
  (/v1/chat/completions "image_url", /v1/responses "input_image"). The
  gateway checks each one (ImageFromDataURL, CheckImageBytes: PNG, JPEG,
  GIF or WebP by its first bytes, no larger than MessageImageMaxBytes) and
  saves it here with SaveMessageImage, as

      <PasClaw home>/chat-images/img-<sha-256 of the bytes>.<ext>

  and the user message carries only that file's name and type
  (TMessage.Images). A session file therefore keeps a reference, never
  megabytes of base64, and the same picture sent twice is one file.

  When a provider builds a request it asks LoadMessageImage for each of a
  user message's pictures and sends them as real image content: Anthropic
  as image blocks (base64), the OpenAI Chat Completions shape as image_url
  parts (a data URL), Gemini as inlineData parts. The relay provider
  cannot carry a picture to its worker and refuses such a request
  (MessageImageRefusal) rather than drop it.

  LoadMessageImage reads ONLY a file directly inside MessageImageDir with
  the img-<hex>.<ext> name SaveMessageImage gives, no larger than the cap,
  whose bytes are the image its type says. A session file that names some
  other path -- edited, or copied from another machine -- cannot make a
  provider read some other file off the disk. A picture that cannot be
  read any more (deleted) is not silently dropped either: the message's
  text says so (MessageImageMissingNote).
*)
unit PasClaw.Providers.MessageImage;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

const
  MessageImageDirName         = 'chat-images';   { under the PasClaw home }
  MessageImageDefaultMaxBytes = Int64(20) * 1024 * 1024;   { decoded, per picture }
  MessageImageDefaultMaxCount = 16;                        { per request }
  { config.json can lower or raise the caps, within these }
  MessageImageCeilingBytes    = Int64(64) * 1024 * 1024;
  MessageImageCeilingCount    = 100;

  MessageImageRefusal = 'this model does not accept images';

type
  { A picture as a provider sends it. }
  TLoadedImage = record
    Mime: string;   { the type its bytes are }
    Data: string;   { base64 }
  end;
  TLoadedImageArray = array of TLoadedImage;

(* The directory pictures are saved in and the only one they are read
   from, with a trailing separator. <PasClaw home>/chat-images unless
   SetMessageImageDir named another ('' goes back to that). *)
function  MessageImageDir: string;
procedure SetMessageImageDir(const Dir: string);

(* The caps: decoded bytes per picture and pictures per request. Out of
   range values (< 1, above the ceiling) fall back to the defaults. Set
   from config.json's gateway.max_image_bytes / gateway.max_images. *)
procedure SetMessageImageLimits(MaxBytes: Int64; MaxCount: Integer);
function  MessageImageMaxBytes: Int64;
function  MessageImageMaxCount: Integer;

(* The type B's first bytes say: image/png, image/jpeg, image/gif or
   image/webp; '' for anything else. *)
function SniffImageMime(const B: TBytes): string;

(* A declared media type as one of the four, lower case ("image/jpg" is
   image/jpeg); '' when it is not one of them. *)
function NormalizeImageMime(const Mime: string): string;

(* Standard base64 (RFC 4648, '+' '/', '=' padding optional; whitespace
   ignored) to bytes. False on any other character, misplaced padding or a
   length no encoder writes. *)
function DecodeBase64Strict(const S: string; out B: TBytes): Boolean;

(* data:<type>[;...];base64,<data> to bytes and their type. Err (a
   sentence for a 400) when it is not a base64 data URL, the type is not
   PNG, JPEG, GIF or WebP, the data does not decode, it decodes to more
   than MaxBytes, or the bytes are not that kind of picture. The type
   returned is the one the bytes are. *)
function ImageFromDataURL(const URL: string; MaxBytes: Int64;
                          out Mime: string; out Bytes: TBytes; out Err: string): Boolean;

(* Bytes fetched from somewhere (an https image URL): no more than
   MaxBytes, and one of the four kinds by their first bytes. Mime is that
   kind. *)
function CheckImageBytes(const Bytes: TBytes; MaxBytes: Int64;
                         out Mime, Err: string): Boolean;

(* Save checked bytes in MessageImageDir (created on demand), named by
   their SHA-256, and describe the file. False with Err when it cannot be
   written. *)
function SaveMessageImage(const Bytes: TBytes; const Mime: string;
                          out Img: TMessageImage; out Err: string): Boolean;

{ A saved picture, for a request: False when it fails any check above. }
function LoadMessageImage(const Img: TMessageImage; out Loaded: TLoadedImage): Boolean;

(* Every picture of M that can be sent, in order; Missing counts the ones
   that could not be. *)
function LoadMessageImages(const M: TMessage; out Missing: Integer): TLoadedImageArray;

{ What a message's text gains when Missing of its pictures are gone. }
function MessageImageMissingNote(Missing: Integer): string;

{ Does any message carry a picture? }
function MessagesHaveImages(const Messages: array of TMessage): Boolean;
function CountMessageImages(const Messages: array of TMessage): Integer;

implementation

uses
  PasClaw.Utils,         { JoinPath, HomeDir }
  PasClaw.Crypto.HMAC,   { SHA256Bytes, BytesToHexLower, BytesToBase64 }
  PasClaw.Crypto.Random; { GetRandomBytes -- a temporary file's name }

var
  GDirOverride: string = '';
  GMaxBytes: Int64 = MessageImageDefaultMaxBytes;
  GMaxCount: Integer = MessageImageDefaultMaxCount;

(* PasClaw.Config.GetHome, spelled out: the provider units build their
   request bodies without the config unit. *)
function PasClawHome: string;
begin
  Result := GetEnvironmentVariable('PASCLAW_HOME');
  if Result = '' then Result := JoinPath(HomeDir, '.pasclaw');
end;

function MessageImageDir: string;
begin
  if GDirOverride <> '' then Result := GDirOverride
  else Result := IncludeTrailingPathDelimiter(ExpandFileName(JoinPath(PasClawHome, MessageImageDirName)));
end;

procedure SetMessageImageDir(const Dir: string);
begin
  if Dir = '' then GDirOverride := ''
  else GDirOverride := IncludeTrailingPathDelimiter(ExpandFileName(Dir));
end;

procedure SetMessageImageLimits(MaxBytes: Int64; MaxCount: Integer);
begin
  if (MaxBytes < 1) or (MaxBytes > MessageImageCeilingBytes) then
    MaxBytes := MessageImageDefaultMaxBytes;
  if (MaxCount < 1) or (MaxCount > MessageImageCeilingCount) then
    MaxCount := MessageImageDefaultMaxCount;
  GMaxBytes := MaxBytes;
  GMaxCount := MaxCount;
end;

function MessageImageMaxBytes: Int64;
begin
  Result := GMaxBytes;
end;

function MessageImageMaxCount: Integer;
begin
  Result := GMaxCount;
end;

function SniffImageMime(const B: TBytes): string;
begin
  Result := '';
  if (Length(B) >= 8) and (B[0] = $89) and (B[1] = $50) and (B[2] = $4E) and
     (B[3] = $47) and (B[4] = $0D) and (B[5] = $0A) and (B[6] = $1A) and (B[7] = $0A) then
    Result := 'image/png'
  else if (Length(B) >= 3) and (B[0] = $FF) and (B[1] = $D8) and (B[2] = $FF) then
    Result := 'image/jpeg'
  else if (Length(B) >= 6) and (B[0] = Ord('G')) and (B[1] = Ord('I')) and
          (B[2] = Ord('F')) and (B[3] = Ord('8')) and
          ((B[4] = Ord('7')) or (B[4] = Ord('9'))) and (B[5] = Ord('a')) then
    Result := 'image/gif'
  else if (Length(B) >= 12) and (B[0] = Ord('R')) and (B[1] = Ord('I')) and
          (B[2] = Ord('F')) and (B[3] = Ord('F')) and (B[8] = Ord('W')) and
          (B[9] = Ord('E')) and (B[10] = Ord('B')) and (B[11] = Ord('P')) then
    Result := 'image/webp';
end;

function NormalizeImageMime(const Mime: string): string;
var
  M: string;
begin
  M := LowerCase(Trim(Mime));
  if M = 'image/jpg' then M := 'image/jpeg';
  if (M = 'image/png') or (M = 'image/jpeg') or (M = 'image/gif') or (M = 'image/webp') then
    Result := M
  else
    Result := '';
end;

function ExtForMime(const Mime: string): string;
begin
  if Mime = 'image/png' then Result := '.png'
  else if Mime = 'image/jpeg' then Result := '.jpg'
  else if Mime = 'image/gif' then Result := '.gif'
  else if Mime = 'image/webp' then Result := '.webp'
  else Result := '';
end;

function B64Value(C: Char): Integer;
begin
  case C of
    'A'..'Z': Result := Ord(C) - Ord('A');
    'a'..'z': Result := Ord(C) - Ord('a') + 26;
    '0'..'9': Result := Ord(C) - Ord('0') + 52;
    '+':      Result := 62;
    '/':      Result := 63;
  else
    Result := -1;
  end;
end;

function DecodeBase64Strict(const S: string; out B: TBytes): Boolean;
var
  i, V, Have, OPos, Pad: Integer;
  Acc: UInt32;
  C: Char;
begin
  Result := False;
  SetLength(B, (Length(S) div 4) * 3 + 3);
  OPos := 0;
  Have := 0;
  Acc := 0;
  Pad := 0;
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if CharInSet(C, [' ', #9, #10, #13]) then Continue;
    if C = '=' then
    begin
      Inc(Pad);
      Continue;
    end;
    if Pad > 0 then Exit;          { data after padding }
    V := B64Value(C);
    if V < 0 then Exit;
    Acc := (Acc shl 6) or UInt32(V);
    Inc(Have);
    if Have = 4 then
    begin
      B[OPos]     := Byte(Acc shr 16);
      B[OPos + 1] := Byte(Acc shr 8);
      B[OPos + 2] := Byte(Acc);
      Inc(OPos, 3);
      Have := 0;
      Acc := 0;
    end;
  end;
  case Have of
    0: if Pad <> 0 then Exit;
    1: Exit;                       { no encoder ends on one character }
    2: begin
         if (Pad <> 0) and (Pad <> 2) then Exit;
         B[OPos] := Byte(Acc shr 4);
         Inc(OPos);
       end;
    3: begin
         if (Pad <> 0) and (Pad <> 1) then Exit;
         B[OPos]     := Byte(Acc shr 10);
         B[OPos + 1] := Byte(Acc shr 2);
         Inc(OPos, 2);
       end;
  end;
  SetLength(B, OPos);
  Result := True;
end;

function CheckImageBytes(const Bytes: TBytes; MaxBytes: Int64;
                         out Mime, Err: string): Boolean;
begin
  Result := False;
  Err := '';
  Mime := '';
  if Length(Bytes) = 0 then
  begin
    Err := 'the image is empty';
    Exit;
  end;
  if Length(Bytes) > MaxBytes then
  begin
    Err := Format('the image is %d bytes; the limit is %d bytes per image',
                  [Int64(Length(Bytes)), MaxBytes]);
    Exit;
  end;
  Mime := SniffImageMime(Bytes);
  if Mime = '' then
  begin
    Err := 'the image is not a PNG, JPEG, GIF or WebP picture';
    Exit;
  end;
  Result := True;
end;

function ImageFromDataURL(const URL: string; MaxBytes: Int64;
                          out Mime: string; out Bytes: TBytes; out Err: string): Boolean;
var
  Comma, Semi: Integer;
  Head, Declared, Params, Data: string;
  Sniffed: string;
begin
  Result := False;
  Mime := '';
  Err := '';
  SetLength(Bytes, 0);
  if LowerCase(Copy(URL, 1, 5)) <> 'data:' then
  begin
    Err := 'not a data URL';
    Exit;
  end;
  Comma := Pos(',', URL);
  if Comma = 0 then
  begin
    Err := 'malformed data URL: no "," before the data';
    Exit;
  end;
  Head := Copy(URL, 6, Comma - 6);
  Semi := Pos(';', Head);
  if Semi > 0 then
  begin
    Declared := Copy(Head, 1, Semi - 1);
    Params := LowerCase(Copy(Head, Semi, MaxInt));
  end
  else
  begin
    Declared := Head;
    Params := '';
  end;
  if (Params = '') or (Copy(Params, Length(Params) - 6, 7) <> ';base64') then
  begin
    Err := 'malformed data URL: the image must be base64 (data:<type>;base64,...)';
    Exit;
  end;
  if NormalizeImageMime(Declared) = '' then
  begin
    if Trim(Declared) = '' then
      Err := 'the data URL names no image type; send image/png, image/jpeg, image/gif or image/webp'
    else
      Err := 'unsupported image type "' + Trim(Declared) +
             '"; send image/png, image/jpeg, image/gif or image/webp';
    Exit;
  end;
  { a cheap bound before decoding: 4 characters carry 3 bytes }
  if (Int64(Length(URL) - Comma) div 4) * 3 > MaxBytes + 3 then
  begin
    Err := Format('the image is larger than the limit of %d bytes per image', [MaxBytes]);
    Exit;
  end;
  Data := Copy(URL, Comma + 1, MaxInt);
  if not DecodeBase64Strict(Data, Bytes) then
  begin
    SetLength(Bytes, 0);
    Err := 'malformed data URL: the base64 data does not decode';
    Exit;
  end;
  if not CheckImageBytes(Bytes, MaxBytes, Sniffed, Err) then
  begin
    SetLength(Bytes, 0);
    Exit;
  end;
  Mime := Sniffed;
  Result := True;
end;

function SaveMessageImage(const Bytes: TBytes; const Mime: string;
                          out Img: TMessageImage; out Err: string): Boolean;
var
  Dir, Name, Full, Tmp: string;
  F: TFileStream;
begin
  Result := False;
  Err := '';
  Img.Mime := '';
  Img.Path := '';
  if (NormalizeImageMime(Mime) = '') or (SniffImageMime(Bytes) <> Mime) then
  begin
    Err := 'not a checked image';
    Exit;
  end;
  Dir := MessageImageDir;
  Name := 'img-' + BytesToHexLower(SHA256Bytes(Bytes)) + ExtForMime(Mime);
  Full := Dir + Name;
  try
    if not DirectoryExists(Dir) then ForceDirectories(Dir);
    if not FileExists(Full) then
    begin
      Tmp := Full + '.' + BytesToHexLower(GetRandomBytes(8)) + '.tmp';
      F := TFileStream.Create(Tmp, fmCreate);
      try
        if Length(Bytes) > 0 then F.WriteBuffer(Bytes[0], Length(Bytes));
      finally
        F.Free;
      end;
      if not RenameFile(Tmp, Full) then
      begin
        DeleteFile(Tmp);
        if not FileExists(Full) then
        begin
          Err := 'could not save the image in ' + Dir;
          Exit;
        end;
      end;
    end;
  except
    on E: Exception do
    begin
      Err := 'could not save the image: ' + E.Message;
      Exit;
    end;
  end;
  Img.Mime := Mime;
  Img.Path := Full;
  Result := True;
end;

function SavedNameOK(const Base, Mime: string): Boolean;
var
  Ext: string;
  i: Integer;
begin
  Result := False;
  Ext := ExtForMime(Mime);
  if (Ext = '') or (Length(Base) <= 4 + Length(Ext)) then Exit;
  if Copy(Base, 1, 4) <> 'img-' then Exit;
  if Copy(Base, Length(Base) - Length(Ext) + 1, Length(Ext)) <> Ext then Exit;
  for i := 5 to Length(Base) - Length(Ext) do
    if not CharInSet(Base[i], ['0'..'9', 'a'..'f']) then Exit;
  Result := True;
end;

function LoadMessageImage(const Img: TMessageImage; out Loaded: TLoadedImage): Boolean;
var
  Full, Mime: string;
  F: TFileStream;
  Bytes: TBytes;
begin
  Result := False;
  Loaded.Mime := '';
  Loaded.Data := '';
  Mime := NormalizeImageMime(Img.Mime);
  if (Mime = '') or (Img.Path = '') then Exit;
  Full := ExpandFileName(Img.Path);
  if ExtractFilePath(Full) <> MessageImageDir then Exit;
  if not SavedNameOK(ExtractFileName(Full), Mime) then Exit;
  if not FileExists(Full) then Exit;
  try
    F := TFileStream.Create(Full, fmOpenRead or fmShareDenyNone);
    try
      if (F.Size < 3) or (F.Size > MessageImageMaxBytes) then Exit;
      SetLength(Bytes, F.Size);
      F.ReadBuffer(Bytes[0], F.Size);
    finally
      F.Free;
    end;
  except
    Exit;
  end;
  if SniffImageMime(Bytes) <> Mime then Exit;
  Loaded.Mime := Mime;
  Loaded.Data := BytesToBase64(Bytes);
  Result := Loaded.Data <> '';
end;

function LoadMessageImages(const M: TMessage; out Missing: Integer): TLoadedImageArray;
var
  i, N: Integer;
  L: TLoadedImage;
begin
  Missing := 0;
  SetLength(Result, Length(M.Images));
  N := 0;
  for i := 0 to High(M.Images) do
    if LoadMessageImage(M.Images[i], L) then
    begin
      Result[N] := L;
      Inc(N);
    end
    else
      Inc(Missing);
  SetLength(Result, N);
end;

function MessageImageMissingNote(Missing: Integer): string;
begin
  if Missing <= 0 then Result := ''
  else if Missing = 1 then
    Result := '[An image attached to this message is no longer available and is not shown.]'
  else
    Result := Format('[%d images attached to this message are no longer available and are not shown.]',
                     [Missing]);
end;

function CountMessageImages(const Messages: array of TMessage): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Messages) do
    Inc(Result, Length(Messages[i].Images));
end;

function MessagesHaveImages(const Messages: array of TMessage): Boolean;
begin
  Result := CountMessageImages(Messages) > 0;
end;

end.
