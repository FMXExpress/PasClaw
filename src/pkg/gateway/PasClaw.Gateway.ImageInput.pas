(*
  PasClaw.Gateway.ImageInput - the pictures in an OpenAI-shaped request.

  /v1/chat/completions content parts:
      {"type":"image_url","image_url":{"url":"data:image/png;base64,...","detail":"auto"}}
  /v1/responses content parts:
      {"type":"input_image","image_url":"data:image/png;base64,..."}
      {"type":"input_image","image_url":"https://example.com/cat.png"}
      {"type":"input_image","file_id":"file-..."}

  Each one is checked and saved (PasClaw.Providers.MessageImage) and the
  user message it is in carries a reference to the file (TMessage.Images).

  A data URL must be base64 and say image/png, image/jpeg, image/gif or
  image/webp, and its bytes must be that kind of picture, no larger than
  MessageImageMaxBytes once decoded. An https URL is fetched HERE, through
  FetchBytesGuarded -- always SSRF-guarded (no private, loopback or
  link-local address, on the URL or any redirect), https only, the same
  cap -- rather than handed to the provider: every provider then gets the
  same checked bytes (Gemini and the local OpenAI-compatible servers take
  no URLs), and the session keeps a picture that a later change at that
  URL cannot alter. PasClaw has no Files API, so a file_id is refused. A
  request may carry MessageImageMaxCount pictures.

  Anything wrong is a 400 with a sentence saying what (ReadContentParts'
  Err), never a picture quietly left out. "detail" is accepted and not
  forwarded.
*)
unit PasClaw.Gateway.ImageInput;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Providers.Types;

type
  { Fetches an https image URL; FetchBytesGuarded unless a test sets one. }
  TImageURLFetch = function(const URL: string; MaxBytes: Integer;
                            out Bytes: TBytes; out Err: string): Boolean;

var
  ImageURLFetch: TImageURLFetch = nil;

(* A message's content array: its text parts joined by line breaks (plain
   strings, "text", "input_text", "output_text", and the text of a nested
   "content" array) and, when ReadImages, its image parts as saved
   pictures added to Images. Count is the pictures read so far in this
   request (the cap is per request). False with Err -- a sentence for a
   400 -- for a picture that cannot be used. With ReadImages False an
   image part is left out and nothing is fetched or saved. *)
function ReadContentParts(Arr: TJsonArray; ReadImages: Boolean; var Count: Integer;
                          out Text: string; var Images: TMessageImageArray;
                          out Err: string): Boolean;

(* Is Obj an image part (or a /v1/responses input item that is one)? Its
   type is image_url, input_image or image, or it has no type and carries
   an image_url. *)
function IsImagePart(Obj: TJsonObject): Boolean;

{ One image part as a saved picture. Count as above; it goes up by one. }
function ReadImagePart(Part: TJsonObject; var Count: Integer;
                       out Img: TMessageImage; out Err: string): Boolean;

(* A data: or https: image URL as a saved picture. Err as above, without
   the "image N:" prefix. *)
function ImageFromURL(const URL: string; out Img: TMessageImage; out Err: string): Boolean;

(* {"error":{"message":Msg,"type":"invalid_request_error"}}, escaped. *)
function ImageErrorJSON(const Msg: string): string;

implementation

uses
  PasClaw.Providers.MessageImage,
  PasClaw.Tools.WebFetch;   { FetchBytesGuarded }

function ImageErrorJSON(const Msg: string): string;
var
  Root, E: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    E := TJsonObject.Create;
    E.PutStr('message', Msg);
    E.PutStr('type', 'invalid_request_error');
    Root.PutObject('error', E);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function IsImagePart(Obj: TJsonObject): Boolean;
var
  T: string;
begin
  Result := False;
  if Obj = nil then Exit;
  T := LowerCase(Trim(Obj.GetStr('type', '')));
  Result := (T = 'image_url') or (T = 'input_image') or (T = 'image') or
            ((T = '') and Obj.Has('image_url'));
end;

function ImageFromURL(const URL: string; out Img: TMessageImage; out Err: string): Boolean;
var
  Bytes: TBytes;
  Mime, FetchErr, U: string;
  Fetch: TImageURLFetch;
begin
  Result := False;
  Img.Mime := '';
  Img.Path := '';
  Err := '';
  U := Trim(URL);
  if U = '' then
  begin
    Err := 'the image URL is empty';
    Exit;
  end;
  if LowerCase(Copy(U, 1, 5)) = 'data:' then
  begin
    if not ImageFromDataURL(U, MessageImageMaxBytes, Mime, Bytes, Err) then Exit;
  end
  else if LowerCase(Copy(U, 1, 8)) = 'https://' then
  begin
    Fetch := ImageURLFetch;
    if not Assigned(Fetch) then Fetch := FetchBytesGuarded;
    if not Fetch(U, Integer(MessageImageMaxBytes), Bytes, FetchErr) then
    begin
      Err := 'could not fetch the image URL: ' + FetchErr;
      Exit;
    end;
    if not CheckImageBytes(Bytes, MessageImageMaxBytes, Mime, Err) then Exit;
  end
  else
  begin
    Err := 'the image URL must be a data: URL (data:image/png;base64,...) or an https:// URL';
    Exit;
  end;
  if not SaveMessageImage(Bytes, Mime, Img, Err) then Exit;
  Result := True;
end;

function ReadImagePart(Part: TJsonObject; var Count: Integer;
                       out Img: TMessageImage; out Err: string): Boolean;
var
  T, URL, Prefix: string;
  UrlObj: TJsonObject;
begin
  Result := False;
  Img.Mime := '';
  Img.Path := '';
  Err := '';
  Prefix := Format('image %d: ', [Count + 1]);
  T := LowerCase(Trim(Part.GetStr('type', '')));
  if T = 'image' then
  begin
    Err := Prefix + 'content part type "image" is not one PasClaw reads; send ' +
           '{"type":"image_url","image_url":{"url":...}} (chat/completions) or ' +
           '{"type":"input_image","image_url":...} (responses)';
    Exit;
  end;
  if Count >= MessageImageMaxCount then
  begin
    Err := Format('too many images: the limit is %d per request', [MessageImageMaxCount]);
    Exit;
  end;
  URL := Part.GetStr('image_url', '');
  if URL = '' then
  begin
    UrlObj := Part.ChildObject('image_url');
    if UrlObj <> nil then
    try
      URL := UrlObj.GetStr('url', '');
    finally
      UrlObj.Free;
    end;
  end;
  if (URL = '') and (Part.GetStr('file_id', '') <> '') then
  begin
    Err := Prefix + 'file_id "' + Part.GetStr('file_id', '') + '" is not known: PasClaw ' +
           'has no Files API; send the image as a data URL or an https URL in image_url';
    Exit;
  end;
  if URL = '' then
  begin
    Err := Prefix + 'the part has no image_url';
    Exit;
  end;
  if not ImageFromURL(URL, Img, Err) then
  begin
    Err := Prefix + Err;
    Exit;
  end;
  Inc(Count);
  Result := True;
end;

procedure AddText(var Acc: string; const S: string);
begin
  if Trim(S) = '' then Exit;
  if Acc <> '' then Acc := Acc + sLineBreak;
  Acc := Acc + S;
end;

function ReadContentParts(Arr: TJsonArray; ReadImages: Boolean; var Count: Integer;
                          out Text: string; var Images: TMessageImageArray;
                          out Err: string): Boolean;
var
  PartObj: TJsonObject;
  NestedArr: TJsonArray;
  PartText, NestedText: string;
  Img: TMessageImage;
  j: Integer;
begin
  Result := False;
  Text := '';
  Err := '';
  if Arr = nil then Exit(True);
  for j := 0 to Arr.Count - 1 do
  begin
    PartText := Arr.ItemStr(j, '');
    if PartText = '' then
    begin
      PartObj := Arr.ItemObject(j);
      if PartObj <> nil then
      try
        if IsImagePart(PartObj) then
        begin
          if ReadImages then
          begin
            if not ReadImagePart(PartObj, Count, Img, Err) then Exit;
            SetLength(Images, Length(Images) + 1);
            Images[High(Images)] := Img;
          end;
          Continue;
        end;
        PartText := PartObj.GetStr('text', '');
        if PartText = '' then PartText := PartObj.GetStr('input_text', '');
        if PartText = '' then PartText := PartObj.GetStr('output_text', '');
        if PartText = '' then
        begin
          NestedArr := PartObj.ChildArray('content');
          if NestedArr <> nil then
          try
            if not ReadContentParts(NestedArr, ReadImages, Count, NestedText, Images, Err) then
              Exit;
            PartText := NestedText;
          finally
            NestedArr.Free;
          end;
        end;
      finally
        PartObj.Free;
      end;
    end;
    AddText(Text, PartText);
  end;
  Result := True;
end;

end.
