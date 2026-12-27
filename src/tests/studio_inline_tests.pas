program studio_inline_tests;
(*
  studio/PasclawInline.pas: a reply's inline Markdown as the web UI's chat
  reads it -- code spans, images, links, citations, <url> and bare URLs,
  bold / italic / strike, the URL rules (schemes, ends, short form, host),
  the image gate, the sources' host and rest, the hosts list -- and what a
  hostile reply must not get: a javascript: link, nested brackets, a URL
  past the limit, a stray marker character.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, PasclawInline;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ', Msg);
    Inc(Failures);
  end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  if Got <> Want then
  begin
    WriteLn('FAIL: ', Msg, ': got "', Got, '", want "', Want, '"');
    Inc(Failures);
  end;
end;

function KindName(K: TInlineKind): string;
begin
  case K of
    ikText: Result := 'T';
    ikCode: Result := 'C';
    ikLink: Result := 'L';
    ikCite: Result := 'N';
    ikImage: Result := 'I';
  else
    Result := '?';
  end;
end;

(* The spans as one line: T"text" C"code" L"text"<url> with +b +i +s. *)
function Dump(const S: string; var Cites: TUrlList): string;
var
  Spans: TInlineSpans;
  I: Integer;
begin
  Spans := InlineSpans(S, Cites);
  Result := '';
  for I := 0 to High(Spans) do
  begin
    if Result <> '' then
      Result := Result + ' ';
    Result := Result + KindName(Spans[I].Kind) + '"' + Spans[I].Text + '"';
    if Spans[I].Url <> '' then
      Result := Result + '<' + Spans[I].Url + '>';
    if Spans[I].Bold then Result := Result + '+b';
    if Spans[I].Italic then Result := Result + '+i';
    if Spans[I].Strike then Result := Result + '+s';
  end;
end;

function D(const S: string): string;
var
  C: TUrlList;
begin
  C := nil;
  Result := Dump(S, C);
end;

procedure TestSpans;
var
  C: TUrlList;
begin
  CheckEq(D('plain words'), 'T"plain words"', 'plain');
  CheckEq(D('a **b** c'), 'T"a " T"b"+b T" c"', 'bold');
  CheckEq(D('a *b* c'), 'T"a " T"b"+i T" c"', 'italic');
  CheckEq(D('a ~~b~~ c'), 'T"a " T"b"+s T" c"', 'strike');
  CheckEq(D('***x***'), 'T"x"+b+i', 'three stars as the web''s regexes take them');
  CheckEq(D('*a' + #10 + 'b*'), 'T"*a' + #10 + 'b*"', 'italic stops at a line end');
  CheckEq(D('**unclosed'), 'T"**unclosed"', 'unclosed bold stays');
  CheckEq(D('2 * 3'), 'T"2 * 3"', 'a lone star');
  CheckEq(D('use `a*b*c` now'), 'T"use " C"a*b*c" T" now"', 'code keeps stars');
  CheckEq(D('`https://x.io`'), 'C"https://x.io"', 'a URL in code is no link');
  CheckEq(D('``'), 'T"``"', 'empty code');
  CheckEq(D('[docs](https://x.io/d)'), 'L"docs"<https://x.io/d>', 'link');
  CheckEq(D('[**docs**](https://x.io/d)'), 'L"docs"<https://x.io/d>', 'link text emphasis');
  CheckEq(D('**see [a](https://x.io)**'), 'T"see "+b L"a"<https://x.io>+b', 'bold across a link');
  CheckEq(D('[`README.md`](https://x.io/r)'), 'L"README.md"<https://x.io/r>', 'code inside link text');
  CheckEq(D('[m](mailto:a@b.c)'), 'L"m"<mailto:a@b.c>', 'mailto link');
  CheckEq(D('[x](javascript:alert(1))'), 'T"[x](javascript:alert(1))"', 'javascript: is text');
  CheckEq(D('[x](JAVASCRIPT:alert(1))'), 'T"[x](JAVASCRIPT:alert(1))"', 'JAVASCRIPT: is text');
  CheckEq(D('[x](file:///etc/passwd)'), 'T"[x](file:///etc/passwd)"', 'file: is text');
  CheckEq(D('[x](HTTPS://x.io)'), 'T"[x](HTTPS://x.io)"', 'capital scheme not a link, as on the web');
  CheckEq(D('[](https://x.io)'), 'T"[](" L"x.io"<https://x.io> T")"', 'empty link text: the bare URL');
  CheckEq(D('[a [b] c](https://x.io)'), 'T"[a [b] c](" L"x.io"<https://x.io> T")"', 'nested brackets');
  CheckEq(D('[a](https://x.io/p q)'), 'T"[a](" L"x.io/p"<https://x.io/p> T" q)"', 'space ends a link URL');
  C := nil;
  CheckEq(Dump('see [1](https://a.io) and [2](https://b.io), [1](https://a.io)', C),
    'T"see " N"1"<https://a.io> T" and " N"2"<https://b.io> T", " N"1"<https://a.io>', 'citations');
  CheckEq(IntToStr(Length(C)), '2', 'two sources');
  CheckEq(Dump('again [9](https://b.io) [x](https://c.io) [3](https://c.io)', C),
    'T"again " N"2"<https://b.io> T" " L"x"<https://c.io> T" " N"3"<https://c.io>',
    'citations numbered across a reply');
  CheckEq(D('[1234](https://a.io)'), 'L"1234"<https://a.io>', 'four digits: a link');
  CheckEq(D('[ 7 ](https://a.io)'), 'N"1"<https://a.io>', 'spaced digit: a citation');
  CheckEq(D('![cat](https://i.io/c.png)'), 'I"cat"<https://i.io/c.png>', 'image');
  CheckEq(D('![](https://i.io/c.png)'), 'I""<https://i.io/c.png>', 'image without alt');
  CheckEq(D('![p](data:image/png;base64,iVBO=)'), 'I"p"<data:image/png;base64,iVBO=>', 'data image');
  CheckEq(D('![p](data:text/html;base64,PHN=)'), 'T"![p](data:text/html;base64,PHN=)"', 'data: not an image');
  CheckEq(D('![p](javascript:x)'), 'T"![p](javascript:x)"', 'javascript image');
  CheckEq(D('![m](mailto:a@b.c)'), 'T"!" L"m"<mailto:a@b.c>', 'mailto is never an image');
  CheckEq(D('go <https://x.io/a b> now'), 'T"go <" L"x.io/a"<https://x.io/a> T" b> now"', 'angle with space');
  CheckEq(D('go <https://x.io/a> now'), 'T"go " L"x.io/a"<https://x.io/a> T" now"', 'angle');
  CheckEq(D('see https://x.io/a.'), 'T"see " L"x.io/a"<https://x.io/a> T"."', 'bare URL, full stop');
  CheckEq(D('(see https://x.io/a_(b))'), 'T"(see " L"x.io/a_(b)"<https://x.io/a_(b)> T")"', 'bare URL, parens');
  CheckEq(D('**https://x.io**'), 'L"x.io"<https://x.io>+b', 'bold URL');
  CheckEq(D('"https://x.io"'), 'T""" L"x.io"<https://x.io> T"""', 'quoted URL');
  CheckEq(D('https://'), 'T"https://"', 'scheme alone');
  CheckEq(D('https://.'), 'T"https://."', 'scheme and a dot');
  CheckEq(D('a' + #1 + 'b'), 'T"a b"', 'a marker in the text');
  CheckEq(D('`![p](https://i.io/p.png)`'), 'C"![p](https://i.io/p.png)"', 'an image in code is code');
  CheckEq(D('![p](data:image/;base64,AA)'), 'T"![p](data:image/;base64,AA)"', 'data image with no type');
  CheckEq(D('https://x.io/a"b'), 'L"x.io/a"<https://x.io/a> T""b"', 'a quote ends a bare URL');
  CheckEq(D('https://x.io/a~'), 'L"x.io/a"<https://x.io/a> T"~"', 'a tilde after a bare URL');
  CheckEq(ShortUrl('https://' + StringOfChar('c', 64)), StringOfChar('c', 64), '64 characters stay whole');
  CheckEq(ShortUrl('https://' + StringOfChar('c', 65)), StringOfChar('c', 61) + #$E2#$80#$A6, '65 are cut');
  CheckEq(D('`a' + #1 + '`'), 'C"a "', 'a marker in code');
end;

procedure TestLongUrl;
var
  U, S: string;
  C: TUrlList;
  Spans: TInlineSpans;
begin
  U := 'https://x.io/' + StringOfChar('a', INLINE_URL_MAX);
  C := nil;
  Spans := InlineSpans('[a](' + U + ')', C);
  Check((Length(Spans) = 1) and (Spans[0].Kind = ikText), 'a link past the limit is text');
  Spans := InlineSpans(U, C);
  Check((Length(Spans) = 1) and (Spans[0].Kind = ikText), 'a bare URL past the limit is text');
  Check(not LinkUrlAllowed(U), 'a URL past the limit is not opened');
  S := 'https://x.io/' + StringOfChar('b', 100);
  Spans := InlineSpans(S, C);
  Check((Length(Spans) = 1) and (Spans[0].Kind = ikLink) and (Spans[0].Url = S), 'a long bare URL');
  CheckEq(Spans[0].Text, Copy('x.io/' + StringOfChar('b', 100), 1, 61) + #$E2#$80#$A6, 'shown short');
  Spans := InlineSpans(StringOfChar('[', 3000) + StringOfChar('*', 3000), C);
  Check(Length(Spans) = 1, 'brackets and stars, nothing made of them');
end;

procedure TestUrls;
var
  Tail, H, R: string;
  L, T: TUrlList;
begin
  Check(LinkUrlAllowed('https://x.io/a'), 'https');
  Check(LinkUrlAllowed('http://x.io'), 'http');
  Check(LinkUrlAllowed('mailto:a@b.c'), 'mailto');
  Check(not LinkUrlAllowed('mailto:'), 'bare mailto');
  Check(not LinkUrlAllowed('javascript:alert(1)'), 'javascript');
  Check(not LinkUrlAllowed('https://'), 'no host');
  Check(not LinkUrlAllowed('https://x.io/a b'), 'space');
  Check(not LinkUrlAllowed('https://x.io/"onmouseover'), 'quote');
  Check(not LinkUrlAllowed('file:///c:/x'), 'file');
  Check(not LinkUrlAllowed(''), 'empty');
  CheckEq(UrlHostOf('https://User:pw@WWW.X.io:8080/p?q#h'), 'www.x.io:8080', 'host');
  CheckEq(UrlHostOf('mailto:a@b.c'), '', 'mailto has no host');
  CheckEq(UrlHostOf('https://x.io'), 'x.io', 'host alone');
  CheckEq(TrimUrlEnd('https://x.io/a).', Tail), 'https://x.io/a', 'trim');
  CheckEq(Tail, ').', 'trim tail');
  CheckEq(TrimUrlEnd('https://w.org/A_(b)', Tail), 'https://w.org/A_(b)', 'kept paren');
  CheckEq(ShortUrl('http://x.io/a'), 'x.io/a', 'short');
  SourceParts('https://www.x.io/a/b?c=1#top', H, R);
  CheckEq(H, 'x.io', 'source host');
  CheckEq(R, '/a/b?c=1', 'source rest');
  SourceParts('https://x.io/', H, R);
  CheckEq(R, '', 'source root');
  L := nil;
  AddUrlsIn('{"url":"https:\/\/i.io\/a.png?x=1\u0026y=2","b":"see https://j.io."}', L);
  CheckEq(HostListToText(L), 'https://i.io/a.png?x=1&y=2 https://j.io', 'urls in a result');
  T := nil;
  UrlListAdd(T, 'https://t.io/p.png');
  L := HostListFromText('Pics.IO, a.b;c.d  pics.io');
  CheckEq(HostListToText(L), 'pics.io a.b c.d', 'hosts list');
  Check(ImageShownByRule('data:image/png;base64,AA', '', nil, nil), 'data image shown');
  Check(ImageShownByRule('https://t.io/p.png', '', T, nil), 'trusted shown');
  Check(not ImageShownByRule('https://t.io/q.png', '', T, nil), 'other URL of a trusted host held');
  Check(ImageShownByRule('https://PICS.io/z.png', '', nil, L), 'allowed host shown');
  Check(ImageShownByRule('http://gw:8080/x.png', 'GW:8080', nil, nil), 'gateway shown');
  Check(not ImageShownByRule('http://gw:9090/x.png', 'gw:8080', nil, nil), 'other port held');
  Check(not ImageShownByRule('https://evil.io/x.png', 'gw', T, L), 'stranger held');
  Check(not ImageShownByRule('javascript:x', '', nil, nil), 'javascript never');
end;

procedure TestMarkup;
var
  C: TUrlList;
begin
  Check(HasInlineMarkup('see https://x.io'), 'url is markup');
  Check(HasInlineMarkup('a `b`'), 'code is markup');
  Check(not HasInlineMarkup('plain'), 'plain');
  C := nil;
  CheckEq(SpansText(InlineSpans('a [1](https://x.io) ![p](https://i.io/p.png) **b**', C)),
    'a [1]  b', 'drawn text');
  Check(SpansHaveLinks(InlineSpans('x https://x.io', C)), 'has links');
  Check(not SpansHaveLinks(InlineSpans('x **y**', C)), 'no links');
end;

begin
  TestSpans;
  TestLongUrl;
  TestUrls;
  TestMarkup;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('studio_inline_tests: OK');
end.
