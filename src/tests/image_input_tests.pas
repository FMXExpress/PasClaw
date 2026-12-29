program image_input_tests;
(*
  Pictures on the gateway's OpenAI routes (PasClaw.Gateway.ImageInput,
  PasClaw.Providers.MessageImage):

    - both request shapes: /v1/chat/completions image_url parts (object
      and string forms) and /v1/responses input_image parts; text parts
      joined as before;
    - what is refused, with a sentence: a type that is not PNG, JPEG, GIF
      or WebP; bytes that are not the picture; a malformed data URL; a
      picture over the size cap; more pictures than the count cap; an
      http:// or other URL; an https URL to a private / loopback address;
      a file_id; a part of type "image"; a picture in a non-user message;
    - an https URL is fetched (a stand-in fetcher here) and checked the
      same way;
    - the saved file: named by its hash, in the chat-images directory, and
      read back only from there, only under that name, only when its
      bytes are the type it says;
    - each provider's request body carries the picture: Anthropic an image
      block, OpenAI Chat Completions an image_url data URL, Gemini an
      inlineData part; the relay refuses ("this model does not accept
      images") and says iisNo;
    - a session keeps a reference, not the bytes, and reads it back; an
      older session file with no "images" loads as before.

  Run with PASCLAW_HOME pointing at a scratch directory.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Crypto.HMAC,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.MessageImage,
  PasClaw.Providers.Anthropic,
  PasClaw.Providers.OpenAI,
  PasClaw.Providers.Gemini,
  PasClaw.Providers.Relay,
  PasClaw.Session.Store,
  PasClaw.Gateway.ImageInput,
  PasClaw.Gateway.Server;

var
  Failures: Integer = 0;
  Passes: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then Inc(Passes)
  else
  begin
    Inc(Failures);
    WriteLn('FAIL: ' + Msg);
  end;
end;

function Bytes(const A: array of Byte): TBytes;
var
  i: Integer;
begin
  SetLength(Result, Length(A));
  for i := 0 to High(A) do Result[i] := A[i];
end;

function Concat(const A, B: TBytes): TBytes;
begin
  SetLength(Result, Length(A) + Length(B));
  if Length(A) > 0 then Move(A[0], Result[0], Length(A));
  if Length(B) > 0 then Move(B[0], Result[Length(A)], Length(B));
end;

function PNG: TBytes;
begin
  Result := Concat(Bytes([$89, $50, $4E, $47, $0D, $0A, $1A, $0A]),
                   StringToBytes('IHDR-the-rest-of-a-png'));
end;

function JPEG: TBytes;
begin
  Result := Concat(Bytes([$FF, $D8, $FF, $E0]), StringToBytes('JFIF-rest'));
end;

function GIF: TBytes;
begin
  Result := StringToBytes('GIF89a-rest-of-gif');
end;

function WEBP: TBytes;
begin
  Result := StringToBytes('RIFF'#4#0#0#0'WEBPVP8 rest');
end;

function DataURL(const Mime: string; const B: TBytes): string;
begin
  Result := 'data:' + Mime + ';base64,' + BytesToBase64(B);
end;

function Contains(const Hay, Needle: string): Boolean;
begin
  Result := Pos(Needle, Hay) > 0;
end;

{ ---- a stand-in for the https fetch ---- }

var
  FetchedURL: string = '';
  FetchReply: TBytes;

function StubFetch(const URL: string; MaxBytes: Integer;
                   out B: TBytes; out Err: string): Boolean;
begin
  FetchedURL := URL;
  B := FetchReply;
  Err := '';
  Result := True;
end;

{ ---- parsing ---- }

function ParseChat(const JSON: string; out Msgs: TMessageArray; out Err: string): Integer;
var
  Req: TJsonObject;
begin
  Req := TJsonObject.Parse(JSON);
  if Req = nil then
  begin
    Err := 'test JSON did not parse';
    Exit(-1);
  end;
  try
    Result := ReadChatRequestMessages(Req, True, Msgs, Err);
  finally
    Req.Free;
  end;
end;

function ParseParts(const JSON: string; out Text: string; out Imgs: TMessageImageArray;
                    out Err: string): Boolean;
var
  Arr: TJsonArray;
  Count: Integer;
begin
  Imgs := nil;
  Count := 0;
  Arr := TJsonArray.Parse(JSON);
  if Arr = nil then
  begin
    Err := 'test JSON did not parse';
    Exit(False);
  end;
  try
    Result := ReadContentParts(Arr, True, Count, Text, Imgs, Err);
  finally
    Arr.Free;
  end;
end;

function ChatOneImage(const URLJSON: string; out Err: string): Integer;
var
  Msgs: TMessageArray;
begin
  Result := ParseChat('{"messages":[{"role":"user","content":[{"type":"text","text":"what is this?"},' +
                      '{"type":"image_url","image_url":{"url":' + URLJSON + '}}]}]}', Msgs, Err);
end;

procedure TestChatShape;
var
  Msgs: TMessageArray;
  Err: string;
  Status: Integer;
begin
  Status := ParseChat('{"messages":[{"role":"system","content":"be brief"},' +
    '{"role":"user","content":[{"type":"text","text":"what is this?"},' +
    '{"type":"image_url","image_url":{"url":"' + DataURL('image/png', PNG) + '","detail":"high"}},' +
    '{"type":"text","text":"and this?"},' +
    '{"type":"image_url","image_url":"' + DataURL('image/jpeg', JPEG) + '"}]}]}', Msgs, Err);
  Check(Status = 200, 'chat: a request with two pictures reads (' + Err + ')');
  if Status <> 200 then Exit;
  Check(Length(Msgs) = 2, 'chat: two messages');
  Check(Msgs[0].Content = 'be brief', 'chat: a string content is the text');
  Check(Msgs[1].Content = 'what is this?' + sLineBreak + 'and this?',
        'chat: the text parts joined, got "' + Msgs[1].Content + '"');
  Check(Length(Msgs[1].Images) = 2, 'chat: both pictures on the user message');
  if Length(Msgs[1].Images) <> 2 then Exit;
  Check(Msgs[1].Images[0].Mime = 'image/png', 'chat: the first is a PNG');
  Check(Msgs[1].Images[1].Mime = 'image/jpeg', 'chat: the second is a JPEG (string image_url form)');
  Check(ExtractFilePath(Msgs[1].Images[0].Path) = MessageImageDir,
        'chat: saved in the chat-images directory');
  Check(ExtractFileName(Msgs[1].Images[0].Path) =
        'img-' + BytesToHexLower(SHA256Bytes(PNG)) + '.png', 'chat: named by its SHA-256');
  Check(FileExists(Msgs[1].Images[0].Path), 'chat: the file is there');

  { the old text-only shapes still read the same }
  Status := ParseChat('{"messages":[{"role":"user","content":"hi"}]}', Msgs, Err);
  Check((Status = 200) and (Msgs[0].Content = 'hi') and (Length(Msgs[0].Images) = 0),
        'chat: a plain string message is as before');
  Status := ParseChat('{"messages":[]}', Msgs, Err);
  Check((Status = 400) and (Err = ''), 'chat: empty messages[] is the old 400');

  { a picture in the assistant's message is not the user's }
  Status := ParseChat('{"messages":[{"role":"assistant","content":[{"type":"image_url",' +
    '"image_url":{"url":"' + DataURL('image/png', PNG) + '"}}]}]}', Msgs, Err);
  Check((Status = 400) and Contains(Err, 'only in user messages'),
        'chat: a picture in an assistant message is a 400: ' + Err);

  { ChatRequestMessages (/v1/context) reads text and saves nothing }
  Check(ChatRequestMessages(TJsonObject.Parse('{"messages":[{"role":"user","content":[' +
    '{"type":"text","text":"t"},{"type":"image_url","image_url":{"url":"data:image/bmp;base64,AAAA"}}]}]}'),
    Msgs) and (Msgs[0].Content = 't') and (Length(Msgs[0].Images) = 0),
    'context: image parts are left out without a 400');
end;

procedure TestResponsesShape;
var
  Text, Err: string;
  Imgs: TMessageImageArray;
begin
  Check(ParseParts('[{"type":"input_text","text":"look"},' +
    '{"type":"input_image","image_url":"' + DataURL('image/gif', GIF) + '","detail":"low"},' +
    '{"type":"input_image","image_url":"' + DataURL('image/webp', WEBP) + '"}]', Text, Imgs, Err),
    'responses: input_image parts read (' + Err + ')');
  Check(Text = 'look', 'responses: the text');
  Check((Length(Imgs) = 2) and (Imgs[0].Mime = 'image/gif') and (Imgs[1].Mime = 'image/webp'),
        'responses: a GIF and a WebP');

  Check(not ParseParts('[{"type":"input_image","file_id":"file-abc123"}]', Text, Imgs, Err) and
        Contains(Err, 'file_id') and Contains(Err, 'no Files API'),
        'responses: a file_id is a clear 400: ' + Err);
  Check(not ParseParts('[{"type":"input_image"}]', Text, Imgs, Err) and Contains(Err, 'no image_url'),
        'responses: an input_image with nothing in it: ' + Err);
  Check(not ParseParts('[{"type":"image","source":{"type":"base64"}}]', Text, Imgs, Err) and
        Contains(Err, '"image"'), 'a part of type "image" is a 400, not skipped: ' + Err);

  { text-only arrays as before, nested content too }
  Check(ParseParts('["a",{"type":"output_text","text":"b"},{"content":[{"text":"c"}]}]',
                   Text, Imgs, Err) and (Text = 'a' + sLineBreak + 'b' + sLineBreak + 'c') and
        (Length(Imgs) = 0), 'responses: text parts flatten as before, got "' + Text + '"');
end;

procedure TestRefusals;
var
  Err: string;
  Msgs: TMessageArray;
  Status: Integer;
  Big: TBytes;
begin
  Check(ChatOneImage('"' + DataURL('image/bmp', PNG) + '"', Err) = 400, 'bmp: refused');
  Check(Contains(Err, 'unsupported image type "image/bmp"'), 'bmp: says so: ' + Err);
  Check(Contains(Err, 'messages[0]: image 1:'), 'the error says where: ' + Err);

  Check(ChatOneImage('"data:image/svg+xml;base64,PHN2Zz4="', Err) = 400, 'svg: refused');
  Check(ChatOneImage('"data:;base64,' + BytesToBase64(PNG) + '"', Err) = 400, 'no type: refused');
  Check(Contains(Err, 'names no image type'), 'no type: says so: ' + Err);

  Check(ChatOneImage('"' + DataURL('image/png', StringToBytes('just some text')) + '"', Err) = 400,
        'text bytes labelled PNG: refused');
  Check(Contains(Err, 'not a PNG, JPEG, GIF or WebP'), 'text bytes: says so: ' + Err);

  Check(ChatOneImage('"data:image/png;base64"', Err) = 400, 'no comma: refused');
  Check(Contains(Err, 'malformed data URL'), 'no comma: malformed: ' + Err);
  Check(ChatOneImage('"data:image/png,' + BytesToBase64(PNG) + '"', Err) = 400, 'not base64: refused');
  Check(Contains(Err, 'must be base64'), 'not base64: says so: ' + Err);
  Check(ChatOneImage('"data:image/png;base64,iVBO!!!!"', Err) = 400, 'bad characters: refused');
  Check(Contains(Err, 'does not decode'), 'bad characters: says so: ' + Err);
  Check(ChatOneImage('"data:image/png;base64,iV=BORw0K"', Err) = 400, 'padding inside: refused');
  Check(ChatOneImage('"data:image/png;base64,iVBORw0KG"', Err) = 400, 'a dangling character: refused');

  { a declared type that the bytes are not, but are another allowed one:
    sent as what the bytes are }
  Status := ParseChat('{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"' +
    DataURL('image/png', JPEG) + '"}}]}]}', Msgs, Err);
  Check((Status = 200) and (Msgs[0].Images[0].Mime = 'image/jpeg'),
        'a JPEG labelled image/png goes out as image/jpeg');
  Status := ParseChat('{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"' +
    DataURL('image/jpg', JPEG) + '"}}]}]}', Msgs, Err);
  Check(Status = 200, 'image/jpg is image/jpeg: ' + Err);

  { size cap }
  SetMessageImageLimits(40, 2);
  SetLength(Big, 41);
  FillChar(Big[0], 41, Ord('x'));
  Move(PNG[0], Big[0], 8);
  Check(ChatOneImage('"' + DataURL('image/png', Big) + '"', Err) = 400, 'over the size cap: refused');
  Check(Contains(Err, 'limit'), 'over the size cap: says the limit: ' + Err);
  SetLength(Big, 40);
  Check(ChatOneImage('"' + DataURL('image/png', Big) + '"', Err) = 200,
        'exactly the size cap: read (' + Err + ')');

  { count cap: per request, across messages }
  Status := ParseChat('{"messages":[{"role":"user","content":[' +
    '{"type":"image_url","image_url":{"url":"' + DataURL('image/png', PNG) + '"}},' +
    '{"type":"image_url","image_url":{"url":"' + DataURL('image/png', PNG) + '"}}]},' +
    '{"role":"user","content":[{"type":"image_url","image_url":{"url":"' +
    DataURL('image/png', PNG) + '"}}]}]}', Msgs, Err);
  Check((Status = 400) and Contains(Err, 'too many images: the limit is 2'),
        'a third picture over a cap of 2: ' + Err);
  SetMessageImageLimits(0, 0);
  Check((MessageImageMaxBytes = MessageImageDefaultMaxBytes) and
        (MessageImageMaxCount = MessageImageDefaultMaxCount), 'out of range limits fall back to defaults');
  SetMessageImageLimits(MessageImageCeilingBytes + 1, MessageImageCeilingCount + 1);
  Check((MessageImageMaxBytes = MessageImageDefaultMaxBytes) and
        (MessageImageMaxCount = MessageImageDefaultMaxCount), 'over the ceiling falls back too');

  { URLs }
  Check(ChatOneImage('"http://example.com/cat.png"', Err) = 400, 'http: refused');
  Check(Contains(Err, 'https://'), 'http: says what is taken: ' + Err);
  Check(ChatOneImage('"file:///etc/passwd"', Err) = 400, 'file: refused');
  Check(ChatOneImage('"https://127.0.0.1/cat.png"', Err) = 400, 'loopback https: refused');
  Check(Contains(Err, 'could not fetch') and Contains(Err, 'loopback (127.0.0.0/8)'),
        'loopback: refused by the SSRF guard, not tried: ' + Err);
  Check((ChatOneImage('"https://169.254.169.254/latest/meta-data"', Err) = 400) and
        Contains(Err, 'link-local'), 'cloud metadata address: refused by the guard: ' + Err);
  Check((ChatOneImage('"https://10.1.2.3/x.png"', Err) = 400) and Contains(Err, 'RFC1918'),
        'private address: refused by the guard: ' + Err);
end;

procedure TestFetch;
var
  Err: string;
  Msgs: TMessageArray;
  Status: Integer;
begin
  ImageURLFetch := StubFetch;
  try
    FetchReply := WEBP;
    Status := ParseChat('{"messages":[{"role":"user","content":[{"type":"image_url",' +
      '"image_url":{"url":"https://example.com/cat.webp"}}]}]}', Msgs, Err);
    Check(Status = 200, 'https: fetched and read (' + Err + ')');
    Check(FetchedURL = 'https://example.com/cat.webp', 'https: the URL was fetched');
    if Status = 200 then
      Check(Msgs[0].Images[0].Mime = 'image/webp', 'https: typed by its bytes');
    FetchReply := StringToBytes('<html>not a picture</html>');
    Check(ChatOneImage('"https://example.com/page"', Err) = 400, 'https: a page that is not a picture');
    Check(Contains(Err, 'not a PNG'), 'https: says so: ' + Err);
  finally
    ImageURLFetch := nil;
  end;
end;

{ ---- saved files ---- }

procedure TestLoad;
var
  Img, Bad: TMessageImage;
  L: TLoadedImage;
  Err, Other: string;
  M: TMessage;
  Missing: Integer;
  Loaded: TLoadedImageArray;
  F: TFileStream;
begin
  Check(SaveMessageImage(PNG, 'image/png', Img, Err), 'save: ' + Err);
  Check(LoadMessageImage(Img, L) and (L.Mime = 'image/png') and (L.Data = BytesToBase64(PNG)),
        'load: the saved picture comes back as base64');
  Check(not SaveMessageImage(PNG, 'image/jpeg', Bad, Err), 'save: bytes that are not the type it says');

  Bad := Img;
  Bad.Mime := 'image/jpeg';
  Check(not LoadMessageImage(Bad, L), 'load: a PNG said to be a JPEG is not sent');
  Bad := Img;
  Bad.Path := MessageImageDir + '..' + PathDelim + ExtractFileName(Img.Path);
  Check(not LoadMessageImage(Bad, L), 'load: a path that climbs out of the directory');
  { a real PNG outside the directory, named as if it were one of ours }
  Other := ExpandFileName(MessageImageDir + '..' + PathDelim + ExtractFileName(Img.Path));
  F := TFileStream.Create(Other, fmCreate);
  try
    F.WriteBuffer(PNG[0], Length(PNG));
  finally
    F.Free;
  end;
  Bad := Img;
  Bad.Path := Other;
  Check(not LoadMessageImage(Bad, L), 'load: a file outside the directory is not read');
  DeleteFile(Other);
  { one of our names, in our directory, but the bytes are not a PNG }
  Other := MessageImageDir + 'img-' + StringOfChar('a', 64) + '.png';
  F := TFileStream.Create(Other, fmCreate);
  try
    F.WriteBuffer(JPEG[0], Length(JPEG));
  finally
    F.Free;
  end;
  Bad := Img;
  Bad.Path := Other;
  Check(not LoadMessageImage(Bad, L), 'load: a .png whose bytes are a JPEG is not sent');
  DeleteFile(Other);
  Bad := Img;
  Bad.Path := MessageImageDir + 'notes.png';
  Check(not LoadMessageImage(Bad, L), 'load: a name SaveMessageImage does not give');
  Bad.Path := MessageImageDir + 'img-zz.png';
  Check(not LoadMessageImage(Bad, L), 'load: not hex');

  M := MakeMessage(mrUser, 'see');
  SetLength(M.Images, 2);
  M.Images[0] := Img;
  M.Images[1] := Img;
  M.Images[1].Path := MessageImageDir + 'img-' + StringOfChar('0', 64) + '.png';
  Loaded := LoadMessageImages(M, Missing);
  Check((Length(Loaded) = 1) and (Missing = 1), 'a deleted picture is counted, not dropped');
  Check(Contains(MessageImageMissingNote(1), 'no longer available'), 'and its note says so');
  Check(Contains(MessageImageMissingNote(2), '2 images'), 'the note counts');
end;

{ ---- providers ---- }

function UserImageMessages: TMessageArray;
var
  Img: TMessageImage;
  Err: string;
begin
  SaveMessageImage(PNG, 'image/png', Img, Err);
  SetLength(Result, 1);
  Result[0] := MakeMessage(mrUser, 'what is in the picture?');
  SetLength(Result[0].Images, 1);
  Result[0].Images[0] := Img;
end;

procedure TestProviders;
var
  Msgs: TMessageArray;
  NoTools: array of TToolDefinition;
  Opts: TChatOptions;
  Body, B64: string;
  J, Part, Src: TJsonObject;
  Arr, Content: TJsonArray;
  Relay: ILLMProvider;
  R: TLLMResponse;
begin
  Msgs := UserImageMessages;
  NoTools := nil;
  Opts := DefaultChatOptions;
  B64 := BytesToBase64(PNG);

  { Anthropic: an image block (base64) before the text block }
  Body := PasClaw.Providers.Anthropic.BuildRequest(Msgs, NoTools, 'claude-sonnet-4-5', Opts,
                                                   NoAnthropicServerTools);
  J := TJsonObject.Parse(Body);
  try
    Arr := J.ChildArray('messages');
    Content := Arr.ItemObject(0).ChildArray('content');
    Part := Content.ItemObject(0);
    Check(Part.GetStr('type', '') = 'image', 'anthropic: an image block first');
    Src := Part.ChildObject('source');
    Check((Src <> nil) and (Src.GetStr('type', '') = 'base64') and
          (Src.GetStr('media_type', '') = 'image/png') and (Src.GetStr('data', '') = B64),
          'anthropic: base64 source with media_type and data');
    Check(Content.ItemObject(1).GetStr('text', '') = 'what is in the picture?', 'anthropic: then the text');
  finally
    J.Free;
  end;

  { OpenAI Chat Completions: text part, then image_url with a data URL }
  Body := BuildOAIRequest(Msgs, NoTools, 'gpt-4o', Opts, NoOpenAIServerTools);
  J := TJsonObject.Parse(Body);
  try
    Arr := J.ChildArray('messages');
    Content := Arr.ItemObject(0).ChildArray('content');
    Check((Content <> nil) and (Content.Count = 2), 'openai: content is two parts');
    Check(Content.ItemObject(0).GetStr('text', '') = 'what is in the picture?', 'openai: the text part');
    Part := Content.ItemObject(1);
    Check(Part.GetStr('type', '') = 'image_url', 'openai: an image_url part');
    Src := Part.ChildObject('image_url');
    Check((Src <> nil) and (Src.GetStr('url', '') = 'data:image/png;base64,' + B64),
          'openai: the picture as a data URL');
  finally
    J.Free;
  end;

  { Gemini: text, then inlineData }
  Body := PasClaw.Providers.Gemini.BuildRequest(Msgs, NoTools, 'gemini-2.5-flash', Opts);
  J := TJsonObject.Parse(Body);
  try
    Arr := J.ChildArray('contents');
    Content := Arr.ItemObject(0).ChildArray('parts');
    Check((Content <> nil) and (Content.Count = 2), 'gemini: two parts');
    Check(Content.ItemObject(0).GetStr('text', '') = 'what is in the picture?', 'gemini: the text part');
    Src := Content.ItemObject(1).ChildObject('inlineData');
    Check((Src <> nil) and (Src.GetStr('mimeType', '') = 'image/png') and (Src.GetStr('data', '') = B64),
          'gemini: inlineData with mimeType and data');
  finally
    J.Free;
  end;

  { pictures only, no text: no empty text block / part }
  Msgs[0].Content := '';
  Body := PasClaw.Providers.Anthropic.BuildRequest(Msgs, NoTools, 'claude-sonnet-4-5', Opts,
                                                   NoAnthropicServerTools);
  Check(not Contains(Body, '"type":"text"') and not Contains(Body, '"type" : "text"'),
        'anthropic: a picture-only message has no empty text block');
  Body := PasClaw.Providers.Gemini.BuildRequest(Msgs, NoTools, 'gemini-2.5-flash', Opts);
  Check(not Contains(Body, '"text"'), 'gemini: a picture-only message has no empty text part');

  { a message with no pictures is exactly as before }
  Msgs[0] := MakeMessage(mrUser, 'plain');
  Body := BuildOAIRequest(Msgs, NoTools, 'gpt-4o', Opts, NoOpenAIServerTools);
  Check(Contains(Body, '"content":"plain"') or Contains(Body, '"content" : "plain"'),
        'openai: a plain message keeps its string content: ' + Body);

  { a picture whose file is gone: the text says so }
  Msgs := UserImageMessages;
  Msgs[0].Images[0].Path := MessageImageDir + 'img-' + StringOfChar('1', 64) + '.png';
  Body := BuildOAIRequest(Msgs, NoTools, 'gpt-4o', Opts, NoOpenAIServerTools);
  Check(Contains(Body, 'no longer available') and not Contains(Body, 'image_url'),
        'openai: a gone picture is said, not sent');

  { the relay cannot carry pictures: it refuses, and says so up front }
  Msgs := UserImageMessages;
  Relay := TRelayProvider.Create('m');
  Check(ProviderImageSupport(Relay, 'm') = iisNo, 'relay: iisNo');
  R := Relay.Chat(Msgs, NoTools, 'm', Opts);
  Check((R.StatusCode = 400) and Contains(R.Content, MessageImageRefusal),
        'relay: refuses a request with pictures: ' + R.Content);
  Check(ProviderImageSupport(nil, 'm') = iisUnknown, 'no provider: unknown');
end;

{ ---- sessions ---- }

procedure TestSession;
var
  S: TSession;
  Msgs: TMessageArray;
  Text: string;
  L: TStringList;
begin
  Msgs := UserImageMessages;
  S := TSession.Create('image-input-test');
  try
    S.Messages := Msgs;
    S.Save;
  finally
    S.Free;
  end;
  L := TStringList.Create;
  try
    L.LoadFromFile(SessionPath('image-input-test'));
    Text := L.Text;
  finally
    L.Free;
  end;
  Check(Contains(Text, '"images"') and Contains(Text, ExtractFileName(Msgs[0].Images[0].Path)),
        'session: the file keeps a reference');
  Check(not Contains(Text, BytesToBase64(PNG)), 'session: and not the bytes');
  S := TSession.Create('image-input-test');
  try
    Check((Length(S.Messages) = 1) and (Length(S.Messages[0].Images) = 1) and
          (S.Messages[0].Images[0].Path = Msgs[0].Images[0].Path) and
          (S.Messages[0].Images[0].Mime = 'image/png'), 'session: the reference reads back');
  finally
    S.Free;
  end;
  S := TSession.Create('');
  try
    Check(S.LoadFromText('{"meta":{"id":"old-one"},"messages":[{"role":"user","content":"hi"}]}') and
          (Length(S.Messages) = 1) and (Length(S.Messages[0].Images) = 0) and
          (S.Messages[0].Content = 'hi'), 'session: an older file with no images loads as before');
  finally
    S.Free;
  end;
end;

procedure TestBase64;
var
  B: TBytes;
begin
  Check(DecodeBase64Strict('aGVsbG8=', B) and (Length(B) = 5), 'base64: padded');
  Check(DecodeBase64Strict('aGVsbG8', B) and (Length(B) = 5), 'base64: unpadded');
  Check(DecodeBase64Strict('aGVs'#10'bG8=', B) and (Length(B) = 5), 'base64: a line break');
  Check(DecodeBase64Strict('', B) and (Length(B) = 0), 'base64: empty');
  Check(not DecodeBase64Strict('aGVsbG8=x', B), 'base64: data after padding');
  Check(not DecodeBase64Strict('aGVsb', B), 'base64: one dangling character');
  Check(not DecodeBase64Strict('aGV*', B), 'base64: a character outside the alphabet');
  Check(not DecodeBase64Strict('aGVsbG8===', B), 'base64: too much padding');
  Check(not DecodeBase64Strict('aG==aGVs', B), 'base64: padding in the middle');
  Check(SniffImageMime(PNG) = 'image/png', 'sniff png');
  Check(SniffImageMime(JPEG) = 'image/jpeg', 'sniff jpeg');
  Check(SniffImageMime(GIF) = 'image/gif', 'sniff gif');
  Check(SniffImageMime(WEBP) = 'image/webp', 'sniff webp');
  Check(SniffImageMime(StringToBytes('BM6')) = '', 'sniff bmp: none');
end;

procedure TestErrorJSON;
var
  J, E: TJsonObject;
begin
  J := TJsonObject.Parse(ImageErrorJSON('say "no"'));
  try
    E := J.ChildObject('error');
    Check((E <> nil) and (E.GetStr('message', '') = 'say "no"') and
          (E.GetStr('type', '') = 'invalid_request_error'), 'the 400 body, escaped');
  finally
    J.Free;
  end;
end;

begin
  if GetEnvironmentVariable('PASCLAW_HOME') = '' then
  begin
    WriteLn('image_input_tests: set PASCLAW_HOME to a scratch directory');
    Halt(2);
  end;
  TestChatShape;
  TestResponsesShape;
  TestRefusals;
  TestFetch;
  TestLoad;
  TestProviders;
  TestSession;
  TestBase64;
  TestErrorJSON;
  if Failures > 0 then
  begin
    WriteLn(Format('image_input_tests: %d FAILED, %d passed', [Failures, Passes]));
    Halt(1);
  end;
  WriteLn(Format('image_input_tests: OK (%d checks)', [Passes]));
end.
