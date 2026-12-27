unit PasclawInline;
(*
  PasclawInline - a reply's inline Markdown as the web UI's chat reads it
  (webui.html renderMarkdown's inline(), mdLink, mdBareUrl, mdImage,
  mdSourcesHTML, mdUrlsIn), with no FMX, so FPC can compile and test it
  (make test-studio-inline); Studio draws the spans (PasclawRichText).

    - InlineSpans: a paragraph cut into spans, in the web's order of
      passes: code spans first (nothing inside one is a link), then images
      ![alt](url), links [text](url), <https://...>, bare URLs; then **bold**,
      *italic* and ~~strike~~ over what is left, across the links (as the
      web's regexes run over its placeholders). A link's text that is a
      number of one to three digits is a citation, numbered by first use
      across the reply (Cites), as the web's pills are.
    - Only http(s) URLs become links and images (and data:image pictures,
      mailto: links); anything else -- javascript:, file:, a scheme in
      capitals the web's regex would not take -- stays text.
    - A bare URL's end: sentence punctuation and a ")" it did not open are
      not part of it (mdTrimUrl); it is shown short (mdShortUrl).
    - Whether an image is shown or held behind Show: a data: picture, a
      URL one of the turn's tools returned, the gateway's own host, or a
      host the person allowed ("Always from ...").
    - A source's host (without www.) and the rest of its address.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

type
  TInlineKind = (ikText, ikCode, ikLink, ikCite, ikImage);

  TInlineSpan = record
    Kind: TInlineKind;
    Text: string;     (* what is drawn; an image's alt text *)
    Url: string;      (* a link's, citation's or image's address *)
    Bold: Boolean;
    Italic: Boolean;
    Strike: Boolean;
  end;

  TInlineSpans = array of TInlineSpan;
  TUrlList = array of string;

const
  (* The longest address made into a link or picture: past it, text. *)
  INLINE_URL_MAX = 8192;

function InlineSpans(const S: string; var Cites: TUrlList): TInlineSpans;
(* The text the spans draw, images left out (they are drawn as blocks). *)
function SpansText(const Spans: TInlineSpans): string;
function SpansHaveLinks(const Spans: TInlineSpans): Boolean;
(* Whether a paragraph has anything InlineSpans styles or links. *)
function HasInlineMarkup(const S: string): Boolean;
(* Whether a link may be opened: http(s) with a host, or mailto:. *)
function LinkUrlAllowed(const Url: string): Boolean;
(* host[:port], lower case; '' for anything not http(s). *)
function UrlHostOf(const Url: string): string;
function ShortUrl(const Url: string): string;
function TrimUrlEnd(const Url: string; out Tail: string): string;
(* Every http(s) URL in a tool's result (JSON escapes undone), into Into. *)
procedure AddUrlsIn(const Text: string; var Into: TUrlList);
function UrlListHas(const L: TUrlList; const U: string): Boolean;
procedure UrlListAdd(var L: TUrlList; const U: string);
function ImageShownByRule(const Url, GatewayHost: string;
  const Trusted, Hosts: TUrlList): Boolean;
procedure SourceParts(const Url: string; out Host, Rest: string);
(* The allowed-hosts list as the INI keeps it: space separated. *)
function HostListFromText(const S: string): TUrlList;
function HostListToText(const L: TUrlList): string;

implementation

uses
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF};

const
  MARK = #1;   (* where a span set aside by an earlier pass stands *)
{$IFDEF FPC}
  ELLIPSIS = #$E2#$80#$A6;
{$ELSE}
  ELLIPSIS = #$2026;
{$ENDIF}
  F_BOLD = 1;
  F_ITALIC = 2;
  F_STRIKE = 4;

type
  TFlags = array of Byte;

function IsSpace(C: Char): Boolean;
begin
  Result := C <= ' ';
end;

function AtText(const S: string; P: Integer; const Sub: string;
  IgnoreCase: Boolean): Boolean;
var
  I: Integer;
  A, B: Char;
begin
  Result := False;
  if (P < 1) or (P + Length(Sub) - 1 > Length(S)) then
    Exit;
  for I := 1 to Length(Sub) do
  begin
    A := S[P + I - 1];
    B := Sub[I];
    if IgnoreCase then
    begin
      A := UpCase(A);
      B := UpCase(B);
    end;
    if A <> B then
      Exit;
  end;
  Result := True;
end;

function UrlListHas(const L: TUrlList; const U: string): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(L) do
    if L[I] = U then
      Exit(True);
  Result := False;
end;

procedure UrlListAdd(var L: TUrlList; const U: string);
begin
  if (U = '') or UrlListHas(L, U) then
    Exit;
  SetLength(L, Length(L) + 1);
  L[High(L)] := U;
end;

function CountChar(const S: string; C: Char): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 1 to Length(S) do
    if S[I] = C then
      Inc(Result);
end;

function TrimUrlEnd(const Url: string; out Tail: string): string;
var
  Last: Char;
begin
  Result := Url;
  Tail := '';
  while Result <> '' do
  begin
    Last := Result[Length(Result)];
    if CharInSet(Last, ['.', ',', ';', ':', '!', '?', '''', '"', '*', '_', '~']) or
      ((Last = ')') and (CountChar(Result, '(') < CountChar(Result, ')'))) then
    begin
      Tail := Last + Tail;
      SetLength(Result, Length(Result) - 1);
    end
    else
      Break;
  end;
end;

function ShortUrl(const Url: string): string;
begin
  Result := Url;
  if AtText(Result, 1, 'https://', True) then
    Delete(Result, 1, 8)
  else if AtText(Result, 1, 'http://', True) then
    Delete(Result, 1, 7);
  if Length(Result) > 64 then
    Result := Copy(Result, 1, 61) + ELLIPSIS;
end;

function SchemeLen(const S: string; P: Integer): Integer;
(* 'https://' or 'http://' at P, lower case as the web's regexes have it. *)
begin
  if AtText(S, P, 'https://', False) then
    Result := 8
  else if AtText(S, P, 'http://', False) then
    Result := 7
  else
    Result := 0;
end;

function UrlHostOf(const Url: string): string;
var
  I, N, At: Integer;
begin
  Result := '';
  N := SchemeLen(LowerCase(Copy(Url, 1, 8)), 1);
  if N = 0 then
    Exit;
  I := N + 1;
  while (I <= Length(Url)) and not CharInSet(Url[I], ['/', '?', '#', '\']) do
    Inc(I);
  Result := Copy(Url, N + 1, I - N - 1);
  At := LastDelimiter('@', Result);
  if At > 0 then
    Delete(Result, 1, At);
  Result := LowerCase(Result);
end;

function LinkUrlAllowed(const Url: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Url = '') or (Length(Url) > INLINE_URL_MAX) then
    Exit;
  for I := 1 to Length(Url) do
    if IsSpace(Url[I]) or CharInSet(Url[I], ['"', '<', '>', '\', '`']) then
      Exit;
  if AtText(Url, 1, 'mailto:', True) then
    Exit(Length(Url) > 7);
  Result := UrlHostOf(Url) <> '';
end;

procedure SourceParts(const Url: string; out Host, Rest: string);
var
  N, I: Integer;
begin
  Host := UrlHostOf(Url);
  Rest := '';
  if Host = '' then
  begin
    Host := Url;
    Exit;
  end;
  if Copy(Host, 1, 4) = 'www.' then
    Delete(Host, 1, 4);
  N := SchemeLen(LowerCase(Copy(Url, 1, 8)), 1);
  I := N + 1;
  while (I <= Length(Url)) and not CharInSet(Url[I], ['/', '?', '#']) do
    Inc(I);
  Rest := Copy(Url, I, MaxInt);
  (* the hash is not part of what the web shows (pathname + search) *)
  N := Pos('#', Rest);
  if N > 0 then
    SetLength(Rest, N - 1);
  if Rest = '/' then
    Rest := '';
end;

function ImageShownByRule(const Url, GatewayHost: string;
  const Trusted, Hosts: TUrlList): Boolean;
var
  H: string;
begin
  if AtText(Url, 1, 'data:image/', True) then
    Exit(True);
  if UrlListHas(Trusted, Url) then
    Exit(True);
  H := UrlHostOf(Url);
  Result := (H <> '') and ((H = LowerCase(GatewayHost)) or UrlListHas(Hosts, H));
end;

procedure AddUrlsIn(const Text: string; var Into: TUrlList);
var
  T, U, Tail: string;
  I, J, N: Integer;
begin
  T := StringReplace(Text, '\/', '/', [rfReplaceAll]);
  T := StringReplace(T, '\u0026', '&', [rfReplaceAll, rfIgnoreCase]);
  I := 1;
  while I <= Length(T) do
  begin
    N := SchemeLen(T, I);
    if N = 0 then
    begin
      Inc(I);
      Continue;
    end;
    J := I + N;
    while (J <= Length(T)) and not IsSpace(T[J]) and
      not CharInSet(T[J], ['"', '''', '<', '>', '\', '`']) do
      Inc(J);
    if J > I + N then
    begin
      U := TrimUrlEnd(Copy(T, I, J - I), Tail);
      if Length(U) > N then
        UrlListAdd(Into, U);
    end;
    I := J;
  end;
end;

function HostListFromText(const S: string): TUrlList;
var
  I, Start: Integer;
  W: string;
begin
  Result := nil;
  Start := 1;
  for I := 1 to Length(S) + 1 do
    if (I > Length(S)) or CharInSet(S[I], [' ', ',', ';', #9]) then
    begin
      W := LowerCase(Trim(Copy(S, Start, I - Start)));
      if W <> '' then
        UrlListAdd(Result, W);
      Start := I + 1;
    end;
end;

function HostListToText(const L: TUrlList): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(L) do
  begin
    if Result <> '' then
      Result := Result + ' ';
    Result := Result + L[I];
  end;
end;

(* ---- the passes ---- *)

type
  TTok = record
    Kind: TInlineKind;
    Text: string;
    Url: string;
  end;

  TWork = record
    S: string;                  (* the text, a MARK for each token *)
    Toks: array of TTok;        (* the tokens, in the order of their marks *)
  end;

function MarksBefore(const S: string; P: Integer): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 1 to P - 1 do
    if S[I] = MARK then
      Inc(Result);
end;

(* What a stretch of the work says, its tokens put back as their text. *)
function Expand(const W: TWork; P, Len: Integer): string;
var
  I, K: Integer;
begin
  Result := '';
  K := MarksBefore(W.S, P);
  for I := P to P + Len - 1 do
    if W.S[I] = MARK then
    begin
      if K <= High(W.Toks) then
        Result := Result + W.Toks[K].Text;
      Inc(K);
    end
    else
      Result := Result + W.S[I];
end;

(* The stretch P..P+Len-1 becomes the token T (tokens inside it are taken
   in), and what follows is Tail then the rest. Returns where to go on. *)
function Put(var W: TWork; P, Len: Integer; const T: TTok;
  const Tail: string): Integer;
var
  Before, Inside, I: Integer;
begin
  Before := MarksBefore(W.S, P);
  Inside := 0;
  for I := P to P + Len - 1 do
    if W.S[I] = MARK then
      Inc(Inside);
  for I := Before to High(W.Toks) - Inside do
    W.Toks[I] := W.Toks[I + Inside];
  SetLength(W.Toks, Length(W.Toks) - Inside);
  SetLength(W.Toks, Length(W.Toks) + 1);
  for I := High(W.Toks) downto Before + 1 do
    W.Toks[I] := W.Toks[I - 1];
  W.Toks[Before] := T;
  W.S := Copy(W.S, 1, P - 1) + MARK + Tail + Copy(W.S, P + Len, MaxInt);
  Result := P + 1 + Length(Tail);
end;

function MakeTok(Kind: TInlineKind; const Text, Url: string): TTok;
begin
  Result.Kind := Kind;
  Result.Text := Text;
  Result.Url := Url;
end;

procedure PassCode(var W: TWork);
var
  I, J: Integer;
begin
  I := 1;
  while I <= Length(W.S) do
  begin
    if W.S[I] <> '`' then
    begin
      Inc(I);
      Continue;
    end;
    J := I + 1;
    while (J <= Length(W.S)) and (W.S[J] <> '`') do
      Inc(J);
    if J > Length(W.S) then
      Exit;
    if J = I + 1 then
    begin
      Inc(I);
      Continue;
    end;
    I := Put(W, I, J - I + 1, MakeTok(ikCode, Copy(W.S, I + 1, J - I - 1), ''), '');
  end;
end;

(* An address in ( ) at P: http(s) (or, for a link, mailto:) and then no
   ) or space; returns its length, 0 when there is none. *)
function UrlAt(const S: string; P: Integer; Mail: Boolean): Integer;
var
  N, J: Integer;
begin
  Result := 0;
  N := SchemeLen(S, P);
  if (N = 0) and Mail and AtText(S, P, 'mailto:', False) then
    N := 7;
  if N = 0 then
    Exit;
  J := P + N;
  while (J <= Length(S)) and (S[J] <> ')') and not IsSpace(S[J]) and
    (S[J] <> MARK) do
    Inc(J);
  if (J = P + N) or (J - P > INLINE_URL_MAX) then
    Exit;
  Result := J - P;
end;

(* data:image/<type>;base64,<data> at P, its length or 0. *)
function DataImageAt(const S: string; P: Integer): Integer;
var
  J, K: Integer;
begin
  Result := 0;
  if not AtText(S, P, 'data:image/', True) then
    Exit;
  J := P + 11;
  K := J;
  while (J <= Length(S)) and CharInSet(S[J], ['a'..'z', 'A'..'Z', '0'..'9', '.', '+', '-']) do
    Inc(J);
  if (J = K) or not AtText(S, J, ';base64,', True) then
    Exit;
  J := J + 8;
  K := J;
  while (J <= Length(S)) and CharInSet(S[J], ['a'..'z', 'A'..'Z', '0'..'9', '+', '/', '=']) do
    Inc(J);
  if J = K then
    Exit;
  Result := J - P;
end;

procedure PassImages(var W: TWork);
var
  I, Close, U: Integer;
begin
  I := 1;
  while I < Length(W.S) do
  begin
    if (W.S[I] <> '!') or (W.S[I + 1] <> '[') then
    begin
      Inc(I);
      Continue;
    end;
    Close := I + 2;
    while (Close <= Length(W.S)) and (W.S[Close] <> ']') do
      Inc(Close);
    if (Close >= Length(W.S)) or (W.S[Close + 1] <> '(') then
    begin
      Inc(I);
      Continue;
    end;
    U := UrlAt(W.S, Close + 2, False);
    if U = 0 then
      U := DataImageAt(W.S, Close + 2);
    if (U = 0) or (Close + 2 + U > Length(W.S)) or (W.S[Close + 2 + U] <> ')') then
    begin
      Inc(I);
      Continue;
    end;
    I := Put(W, I, Close + 2 + U - I + 1, MakeTok(ikImage,
      Expand(W, I + 2, Close - I - 2), Copy(W.S, Close + 2, U)), '');
  end;
end;

function IsCiteText(const T: string): Boolean;
var
  S: string;
  I: Integer;
begin
  S := Trim(T);
  Result := (Length(S) >= 1) and (Length(S) <= 3);
  for I := 1 to Length(S) do
    if not CharInSet(S[I], ['0'..'9']) then
      Exit(False);
end;

function NoEmphasis(const T: string): string;
begin
  Result := StringReplace(T, '**', '', [rfReplaceAll]);
end;

procedure PassLinks(var W: TWork; var Cites: TUrlList);
var
  I, Close, U, N: Integer;
  T, Url: string;
begin
  I := 1;
  while I <= Length(W.S) do
  begin
    if W.S[I] <> '[' then
    begin
      Inc(I);
      Continue;
    end;
    Close := I + 1;
    while (Close <= Length(W.S)) and (W.S[Close] <> ']') do
      Inc(Close);
    if (Close = I + 1) or (Close >= Length(W.S)) or (W.S[Close + 1] <> '(') then
    begin
      Inc(I);
      Continue;
    end;
    U := UrlAt(W.S, Close + 2, True);
    if (U = 0) or (Close + 2 + U > Length(W.S)) or (W.S[Close + 2 + U] <> ')') then
    begin
      Inc(I);
      Continue;
    end;
    Url := Copy(W.S, Close + 2, U);
    T := Expand(W, I + 1, Close - I - 1);
    if IsCiteText(T) then
    begin
      N := 0;
      while (N <= High(Cites)) and (Cites[N] <> Url) do
        Inc(N);
      if N > High(Cites) then
        UrlListAdd(Cites, Url);
      I := Put(W, I, Close + 2 + U - I + 1, MakeTok(ikCite, IntToStr(N + 1), Url), '');
    end
    else
      I := Put(W, I, Close + 2 + U - I + 1, MakeTok(ikLink, NoEmphasis(T), Url), '');
  end;
end;

procedure PassAngle(var W: TWork);
var
  I, J, N: Integer;
  Url: string;
begin
  I := 1;
  while I <= Length(W.S) do
  begin
    N := 0;
    if W.S[I] = '<' then
      N := SchemeLen(W.S, I + 1);
    if N = 0 then
    begin
      Inc(I);
      Continue;
    end;
    J := I + 1 + N;
    while (J <= Length(W.S)) and (W.S[J] <> '>') and not IsSpace(W.S[J]) and
      (W.S[J] <> MARK) do
      Inc(J);
    if (J > Length(W.S)) or (W.S[J] <> '>') or (J = I + 1 + N) or
      (J - I > INLINE_URL_MAX) then
    begin
      Inc(I);
      Continue;
    end;
    Url := Copy(W.S, I + 1, J - I - 1);
    I := Put(W, I, J - I + 1, MakeTok(ikLink, ShortUrl(Url), Url), '');
  end;
end;

procedure PassBare(var W: TWork);
var
  I, J, N: Integer;
  Url, Tail: string;
begin
  I := 1;
  while I <= Length(W.S) do
  begin
    N := SchemeLen(W.S, I);
    if N = 0 then
    begin
      Inc(I);
      Continue;
    end;
    J := I + N;
    while (J <= Length(W.S)) and not IsSpace(W.S[J]) and (W.S[J] <> MARK) and
      not CharInSet(W.S[J], ['"', '''', '<', '>']) do
      Inc(J);
    Url := TrimUrlEnd(Copy(W.S, I, J - I), Tail);
    if (Length(Url) <= N) or (Length(Url) > INLINE_URL_MAX) then
    begin
      I := J;
      Continue;
    end;
    I := Put(W, I, J - I, MakeTok(ikLink, ShortUrl(Url), Url), Tail);
  end;
end;

(* One emphasis pass: Delim, then at least one character that is not the
   delimiter's first (nor, for one star, a line end), then Delim: the
   delimiters go, the characters between take Flag. *)
procedure PassEmph(var S: string; var Flags: TFlags; const Delim: string;
  Flag: Byte; NoNewline: Boolean);
var
  I, J, K, D, N: Integer;
  OutS: string;
  OutF: TFlags;

  procedure Emit(C: Char; F: Byte);
  begin
    Inc(N);
    if N > Length(OutS) then
    begin
      SetLength(OutS, N * 2 + 16);
      SetLength(OutF, N * 2 + 16);
    end;
    OutS[N] := C;
    OutF[N - 1] := F;
  end;

begin
  D := Length(Delim);
  N := 0;
  OutS := '';
  OutF := nil;
  I := 1;
  while I <= Length(S) do
  begin
    if AtText(S, I, Delim, False) then
    begin
      J := I + D;
      while (J <= Length(S)) and (S[J] <> Delim[1]) and
        not (NoNewline and CharInSet(S[J], [#10, #13])) do
        Inc(J);
      if (J > I + D) and AtText(S, J, Delim, False) then
      begin
        for K := I + D to J - 1 do
          Emit(S[K], Flags[K - 1] or Flag);
        I := J + D;
        Continue;
      end;
    end;
    Emit(S[I], Flags[I - 1]);
    Inc(I);
  end;
  SetLength(OutS, N);
  SetLength(OutF, N);
  S := OutS;
  Flags := OutF;
end;

function InlineSpans(const S: string; var Cites: TUrlList): TInlineSpans;
var
  W: TWork;
  Flags: TFlags;
  I, K: Integer;
  Run: string;
  RunF: Byte;
  Spans: TInlineSpans;

  procedure Add(Kind: TInlineKind; const Text, Url: string; F: Byte);
  begin
    if (Kind = ikText) and (Text = '') then
      Exit;
    SetLength(Spans, Length(Spans) + 1);
    Spans[High(Spans)].Kind := Kind;
    Spans[High(Spans)].Text := Text;
    Spans[High(Spans)].Url := Url;
    Spans[High(Spans)].Bold := (F and F_BOLD) <> 0;
    Spans[High(Spans)].Italic := (F and F_ITALIC) <> 0;
    Spans[High(Spans)].Strike := (F and F_STRIKE) <> 0;
  end;

begin
  Spans := nil;
  (* a MARK in the text itself would pass for one of ours *)
  W.S := StringReplace(S, MARK, ' ', [rfReplaceAll]);
  W.Toks := nil;
  PassCode(W);
  PassImages(W);
  PassLinks(W, Cites);
  PassAngle(W);
  PassBare(W);
  SetLength(Flags, Length(W.S));
  for I := 0 to High(Flags) do
    Flags[I] := 0;
  PassEmph(W.S, Flags, '**', F_BOLD, False);
  PassEmph(W.S, Flags, '*', F_ITALIC, True);
  PassEmph(W.S, Flags, '~~', F_STRIKE, False);
  Run := '';
  RunF := 0;
  K := 0;
  for I := 1 to Length(W.S) do
  begin
    if (W.S[I] = MARK) or (Flags[I - 1] <> RunF) then
    begin
      Add(ikText, Run, '', RunF);
      Run := '';
      RunF := Flags[I - 1];
    end;
    if W.S[I] = MARK then
    begin
      if K <= High(W.Toks) then
        Add(W.Toks[K].Kind, W.Toks[K].Text, W.Toks[K].Url, Flags[I - 1]);
      Inc(K);
    end
    else
      Run := Run + W.S[I];
  end;
  Add(ikText, Run, '', RunF);
  Result := Spans;
end;

function SpansText(const Spans: TInlineSpans): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(Spans) do
    if Spans[I].Kind = ikCite then
      Result := Result + '[' + Spans[I].Text + ']'
    else if Spans[I].Kind <> ikImage then
      Result := Result + Spans[I].Text;
end;

function SpansHaveLinks(const Spans: TInlineSpans): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Spans) do
    if (Spans[I].Kind = ikLink) or (Spans[I].Kind = ikCite) then
      Exit(True);
  Result := False;
end;

function HasInlineMarkup(const S: string): Boolean;
begin
  Result := (Pos('`', S) > 0) or (Pos('](', S) > 0) or (Pos('*', S) > 0) or
    (Pos('~~', S) > 0) or (Pos('http://', S) > 0) or (Pos('https://', S) > 0);
end;

end.
