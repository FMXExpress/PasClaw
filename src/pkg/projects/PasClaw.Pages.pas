(*
  PasClaw.Pages - answers as pages.

  A search or a question about your own data ends as an HTML document on the
  desktop, not as a wall of chat text: sections, tables, comparison grids, and
  citations as real links, laid out to fit the answer. Pages live in the
  active workspace so the browsing history IS part of the workspace:

    <workspace>/pages/
      P0001/
        page.json     { id, title, query, kind, created, sources[] }
        index.html    the rendered document

  Two rules this unit enforces rather than asks for:

  1. THE SOURCES STRIP IS NOT OPTIONAL. RenderDocument wraps whatever the
     model produced in a shell that ends with a provenance footer listing
     every source and the generation time. The model cannot omit it, because
     the model never writes the outer document -- it writes the body, and
     this unit writes the frame. A rendered page reads as more authoritative
     than chat text, so it has to carry its receipts.

  2. NO SCRIPTS. A page is a document. The body is rebuilt from an
     allowlist of elements and attributes before it is framed (no <script>,
     no event handlers, no javascript: URLs -- see SanitizeBodyHTML), and
     the gateway serves it under a script-free, sandboxed CSP. Belt and
     braces, because the body is model-authored text derived from web pages
     that may themselves be hostile -- and because a promoted page becomes
     an app that MAY run script, where the sanitiser is all that is left.

  Grounding is the caller's job -- BuildPagePrompt tells the agent to search,
  read, and cite -- but "no sources" is representable and renders as an
  explicit "could not ground this" page rather than a confident-looking one.
*)
unit PasClaw.Pages;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, StrUtils;

type
  TPageKind = (pkSearch, pkData, pkReport, pkResearch);

  TPageSource = record
    Title: string;
    URL:   string;    { http(s) for web citations, or a workspace path }
  end;
  TPageSourceArray = array of TPageSource;

  TPageInfo = record
    Id:      string;   { 'P0001' }
    Title:   string;
    Query:   string;
    Kind:    TPageKind;
    Created: string;
    Sources: TPageSourceArray;
    Path:    string;   { absolute path to index.html }
  end;
  TPageInfoArray = array of TPageInfo;

function PageKindToStr(K: TPageKind): string;
function StrToPageKind(const S: string): TPageKind;

function PagesRoot: string;
function PageDir(const Id: string): string;      { '' when Id is malformed }

{ Instructions handed to the agent for producing a page body. Kept here, next
  to the renderer that consumes the output, so the contract between them is
  visible in one file. }
function BuildPagePrompt(const Query: string; Kind: TPageKind): string;

(* The prompt for REVISING an existing page.

   A browser where every question throws away the last answer is a search
   box, not a browser. When a page is open, a follow-up usually means "the
   same document, changed" -- add a column, drop the caveats, sort it the
   other way -- and starting from scratch loses both the content and
   whatever the model got right the first time.

   PriorHTML is the rendered body of the page being revised. It is handed
   back to the model as the thing to edit, which is also why revision stays
   a NEW page rather than an in-place edit: a page is the record of an
   answer at a time, and the old one has to survive to stay true. *)
function BuildRevisePrompt(const PriorQuery, Followup: string;
  Kind: TPageKind; const PriorHTML: string): string;

(* The prompt for one DEEPENING round of a research page.

   Deep research used to be one three-phase turn, however large the
   question. This prompt turns it into a loop that runs until saturated,
   and the loop is improve-shaped on purpose: it has a NUMBER, and the
   number is independent sources actually read. Each round must either
   grow that number -- find sources the report has not used, and fold what
   they say into a complete revision -- or say the one word SATURATED,
   which is the round reporting that the number cannot be moved. The
   caller counts sources before and after and stops when they stop
   growing, so a round claiming progress without new evidence ends the
   loop just the same as one admitting saturation. *)
function BuildDeepenPrompt(const Query, PriorHTML,
  PriorSourcesJSON: string): string;

{ The largest report a deepening round can be handed.

  A round returns the COMPLETE revised body and the caller swaps the
  report for it, so the model must see all of what it is replacing --
  showing it a truncated report would turn "improve this" into "delete
  the tail you were never shown". Past this size the loop stops instead
  of truncating. }
const
  MaxDeepenPrior = 24 * 1024;

function DeepenFitsBudget(const PriorHTML: string): Boolean;

{ True when a deepening round declared saturation instead of returning a
  revised page. Case-insensitive; tolerates surrounding whitespace and a
  trailing period, nothing more -- a reply that MENTIONS saturation while
  carrying a page is a page. }
function ReplyIsSaturated(const Reply: string): Boolean;

{ How many usable entries a SOURCES: array carries -- ParseSources'
  counting rules (blank title+url entries are dropped, garbage parses to
  zero), exposed so the saturation loop and the tests measure with the
  same ruler. }
function CountSources(const JSONArray: string): Integer;

{ Wrap a model-authored body in the page shell: styling that inherits the
  desktop's palette, a title header, and the mandatory sources footer.
  BodyHTML is sanitised here -- callers pass raw model output. }
function RenderDocument(const Title, Query: string; Kind: TPageKind;
  const BodyHTML: string; const Sources: TPageSourceArray): string;

{ Rebuild model-authored HTML from an allowlist of elements and
  attributes: no scripts, event handlers, javascript: URLs, frames, forms
  or comments survive. Exposed for tests -- this is a security boundary,
  not a nicety. }
function SanitizeBodyHTML(const S: string): string;

{ Persist a page and return its id. Sources may be empty, which renders the
  ungrounded notice rather than silently looking authoritative. }
function SavePage(const Title, Query: string; Kind: TPageKind;
  const BodyHTML: string; const Sources: TPageSourceArray;
  out Err: string): string;

function ListPages: TPageInfoArray;
function GetPage(const Id: string; out Info: TPageInfo): Boolean;
function DeletePage(const Id: string; out Err: string): Boolean;

(* Parse a sources array out of the agent's JSON reply:
     [{"title":"...","url":"..."}, ...]
   Paren-star delimiters: the literal brace in the JSON example would close a
   curly-brace comment early. *)
function ParseSources(const JSONArray: string): TPageSourceArray;

(* Promote a page into an app.

   "Make this interactive" is the plan's pitch in miniature: the thing the
   agent just showed you stops being a document you read and becomes
   software you own. Mechanically it is a copy -- the rendered page becomes
   a new project's app/index.html with kind `html` -- and the copying is
   deliberate. A page is the record of an answer at a time; editing it in
   place would falsify the history. The app is the part that changes.

   Two things travel with it on purpose:

     - The sources footer. Provenance does not stop mattering because the
       document became editable.
     - A pasclaw.js tag. The page has no scripts (it was sanitised), so the
       app starts inert -- but the SDK is wired for the first "now make it
       sort by date".

   ATitle names the project and the app. Pass '' to fall back to the
   page's own title -- which, for a generated page, IS THE QUESTION that
   produced it, because DesktopPageGenerator seeds Title from Query and
   nothing replaces it. That is how "what is a pomodoro timer" became a
   project name, an app name, a slug and an icon caption, permanently.
   The desktop passes a cleaned title so the app is named after the
   subject rather than after the sentence that asked about it.

   Returns the new project slug, or '' with Err set. *)
function PromotePage(const PageId, PreferredName, ATitle: string;
  out Err: string): string; overload;
function PromotePage(const PageId, PreferredName: string;
  out Err: string): string; overload;

implementation

uses
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Workspaces,
  PasClaw.Projects.Store,
  PasClaw.Apps;

function PageKindToStr(K: TPageKind): string;
begin
  case K of
    pkData:     Result := 'data';
    pkReport:   Result := 'report';
    pkResearch: Result := 'research';
    else        Result := 'search';
  end;
end;

function StrToPageKind(const S: string): TPageKind;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  if      L = 'data'     then Result := pkData
  else if L = 'report'   then Result := pkReport
  else if L = 'research' then Result := pkResearch
  else Result := pkSearch;
end;

function PagesRoot: string;
begin
  Result := WorkspacePath('pages');
end;

function IsPageId(const Id: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if Length(Id) < 2 then Exit;
  if (Id[1] <> 'P') and (Id[1] <> 'p') then Exit;
  for I := 2 to Length(Id) do
    if not CharInSet(Id[I], ['0'..'9']) then Exit;
  Result := True;
end;

function PageDir(const Id: string): string;
begin
  if not IsPageId(Id) then Exit('');
  Result := JoinPath(PagesRoot, UpperCase(Id));
end;

{ ----------------------------------------------------------------- prompt -- }

function BuildRevisePrompt(const PriorQuery, Followup: string;
  Kind: TPageKind; const PriorHTML: string): string;
const
  { Enough of the old page for the model to work from without spending the
    whole context window on markup it is about to rewrite. }
  MaxPrior = 24 * 1024;
var
  Prior: string;
begin
  Prior := PriorHTML;
  if Length(Prior) > MaxPrior then
    Prior := Copy(Prior, 1, MaxPrior) + sLineBreak + '<!-- truncated -->';
  Result :=
    BuildPagePrompt(Followup, Kind) + sLineBreak + sLineBreak +
    'REVISION. You are not starting a new document. The user is looking at ' +
    'a page you produced for the question "' + PriorQuery + '", and has ' +
    'now asked: "' + Followup + '".' + sLineBreak +
    'Treat that as a change to the page below, not a new topic. Keep what ' +
    'still answers the question, change what the follow-up asks for, and ' +
    'return the COMPLETE revised body -- not a diff and not a fragment.' +
    sLineBreak + sLineBreak +
    'The page as it stands:' + sLineBreak + Prior;
end;

function DeepenFitsBudget(const PriorHTML: string): Boolean;
begin
  Result := Length(PriorHTML) <= MaxDeepenPrior;
end;

function BuildDeepenPrompt(const Query, PriorHTML,
  PriorSourcesJSON: string): string;
var
  Prior: string;
begin
  (* No truncation here, deliberately.

     A deepening round returns the COMPLETE revised body and the caller
     replaces the report with it. Show the model two thirds of the
     report and it rewrites what it saw -- the rest is not edited, it is
     DELETED, silently, by a round that was supposed to improve things.
     Callers ask DeepenFitsBudget first and stop deepening when a report
     has outgrown the budget; a report that large has usually earned its
     saturation anyway. *)
  Prior := PriorHTML;
  Result :=
    'DEEP RESEARCH -- CONTINUATION ROUND.'#10#10 +
    'A report already exists for this request. Your job this round is to ' +
    'make it MORE GROUNDED, measured one way: the number of independent ' +
    'sources it actually rests on.'#10#10 +
    'REQUEST: ' + Query + #10#10 +
    'Sources the report already uses:'#10 + Trim(PriorSourcesJSON) + #10#10 +
    'Do this:'#10 +
    '1. Find what is MISSING. Name the sub-questions the report answers ' +
      'thinly, from one source, or not at all. Those are this round''s ' +
      'targets -- re-reading what you already cited is not progress.'#10 +
    '2. Search for those specifically, and web_fetch what looks ' +
      'promising. Prefer sources INDEPENDENT of the ones listed above: a ' +
      'different outlet repeating the same wire story is not a second ' +
      'source. Disagreement with the existing report is the most valuable ' +
      'thing you can find.'#10 +
    '3. Return the COMPLETE revised body -- not a diff, not an appendix -- ' +
      'with the new evidence folded into the sections it belongs to, and ' +
      'the SOURCES: line listing every source the report now rests on, ' +
      'the old ones included.'#10#10 +
    'STOPPING. If you searched and found nothing genuinely new -- no ' +
    'source that is not already listed, nothing that changes or ' +
    'strengthens a claim -- then this line, alone, is the whole reply:'#10 +
    'SATURATED'#10 +
    'Say it honestly and early. A round that pads the report with ' +
    'rewording, or re-cites a listed source as if it were new, costs the ' +
    'user time and buys nothing; saying SATURATED is the correct, ' +
    'expected way for this loop to end.'#10#10 +
    'The report as it stands:'#10 + Prior;
end;

function ReplyIsSaturated(const Reply: string): Boolean;
var
  S: string;
begin
  S := Trim(Reply);
  while (S <> '') and (S[Length(S)] = '.') do
    SetLength(S, Length(S) - 1);
  Result := SameText(Trim(S), 'SATURATED');
end;

function CountSources(const JSONArray: string): Integer;
{ DISTINCT urls, not array entries.

  The loop's whole stopping rule is "did this round find evidence the
  report did not already rest on", and a round that re-lists a source it
  was explicitly shown would otherwise raise the count and buy itself
  another round -- the exact padding behaviour the measurement exists to
  catch. Compared case-insensitively and without a trailing slash, since
  the same page cited twice rarely comes back spelled identically.

  An entry with no url falls back to its title, so a source that is a
  book or a paper still counts once rather than not at all. }
var
  Src: TPageSourceArray;
  Seen: TStringList;
  I: Integer;
  Key: string;
begin
  Result := 0;
  Src := ParseSources(JSONArray);
  if Length(Src) = 0 then Exit;
  Seen := TStringList.Create;
  try
    Seen.Sorted := True;
    Seen.Duplicates := dupIgnore;
    for I := 0 to High(Src) do
    begin
      Key := LowerCase(Trim(Src[I].URL));
      while (Key <> '') and (Key[Length(Key)] = '/') do
        SetLength(Key, Length(Key) - 1);
      if Key = '' then Key := 'title:' + LowerCase(Trim(Src[I].Title));
      if Key = 'title:' then Continue;
      if Seen.IndexOf(Key) < 0 then Seen.Add(Key);
    end;
    Result := Seen.Count;
  finally
    Seen.Free;
  end;
end;

function BuildPagePrompt(const Query: string; Kind: TPageKind): string;
var
  S: string;
begin
  S := 'Produce an HTML DOCUMENT BODY that answers the request below. ' +
       'The user reads this as a page on their desktop, not as chat text.'#10#10 +
       'REQUEST: ' + Query + #10#10;

  case Kind of
    pkSearch:
      S := S +
        'Ground it: use web_search to find sources, web_fetch to read the ' +
        'promising ones, and answer from what you actually read. Cite ' +
        'inline with <a href="...">, using the real URLs you fetched.'#10;
    pkData:
      S := S +
        'Answer from the user''s own workspace: read the relevant files, ' +
        'memory notes, project manifests and session data with the tools ' +
        'you have. Link to what you used with <a href="...">.'#10;
    pkReport:
      S := S +
        'Compose a report from what you have already gathered this turn. ' +
        'Attribute each section to its source.'#10;
    (* Deep research. The difference from pkSearch is not "try harder" --
       it is a named three-phase shape the model is told to follow, because
       one search-and-summarise pass is what pkSearch already does and
       asking for more of it produces a longer version of the same answer.

       PLAN forces the question to be decomposed before anything is read,
       so the reading is directed rather than opportunistic. READ demands
       breadth AND disagreement, because a report assembled from sources
       that all agree is usually a report assembled from one source and its
       copies. SYNTHESISE separates what was found from what it means, so
       the reader can tell which is which. *)
    pkResearch:
      S := S +
        'This is a DEEP RESEARCH request. Work in three phases and do not ' +
        'skip ahead.'#10#10 +
        '1. PLAN. Before searching, break the request into the specific ' +
        'sub-questions that would have to be answered for the whole thing ' +
        'to be answered. State them.'#10 +
        '2. READ. Search for each sub-question separately, and web_fetch ' +
        'the promising results -- a snippet is not a source. Aim for ' +
        'several INDEPENDENT sources, not several pages repeating one. ' +
        'Where they disagree, read enough to say why.'#10 +
        '3. SYNTHESISE. Structure the page by sub-question, not by source. ' +
        'Keep what you found separate from what you conclude from it, and ' +
        'mark disagreement between sources where you found it.'#10#10 +
        'Cite inline with <a href="...">, using the real URLs you fetched. ' +
        'Where the evidence is thin, say so in the section it belongs to ' +
        'rather than at the end -- a caveat readers meet after the claim ' +
        'has done its work is a caveat that arrived too late.'#10;
  end;

  Result := S + #10 +
    'RULES'#10 +
    '- Output ONLY the body markup: headings, paragraphs, tables, lists. ' +
      'No <html>, <head>, <body> or <style> wrapper -- the desktop supplies ' +
      'those and will discard yours.'#10 +
    '- NO <script>, no inline event handlers, no javascript: URLs. They are ' +
      'stripped before the page is saved, so anything relying on them breaks.'#10 +
    '- Choose the layout that fits the answer. A comparison wants a <table>; ' +
      'a procedure wants an <ol>; a survey wants sections with <h2>. This ' +
      'freedom is the whole reason the answer is a page and not a paragraph.'#10 +
    '- Say what you do not know. An unanswerable part of the request gets a ' +
      'sentence saying so, never a plausible-sounding filler.'#10 +
    '- Do not invent sources, quotes, figures or URLs. Every factual claim ' +
      'must trace to something you actually read this turn.'#10#10 +
    'Then, on a final line by itself, emit the sources you used as JSON:'#10 +
    'SOURCES: [{"title":"...","url":"..."}]'#10 +
    'Emit SOURCES: [] if you genuinely could not ground the answer -- the ' +
    'page will be labelled as ungrounded, which is the honest outcome.';
end;

{ ------------------------------------------------------------- sanitising -- }

(* An ALLOWLIST sanitiser, tokenising the way the HTML spec does.

   The body is model-authored and derived from web pages that may be
   hostile, and a page does not stay a page: PromotePage copies it into an
   `html` app, whose CSP lets inline script run. So this function, not the
   page CSP, is the boundary that matters once a page is promoted.

   The earlier version was a denylist of string searches ("<script",
   " on...=", "javascript:"), and every search was a guess about how a
   browser splits markup. The guesses missed: a `/` separates attributes
   as well as whitespace does, a form feed is whitespace, a quoted value
   needs nothing after it before the next attribute, and a scheme can be
   spelled with character references or padded with tabs.

   This version does not guess. It splits the input into text, comments
   and tags by the spec's tokenizer rules, and then WRITES A NEW DOCUMENT:

     - text, with every `<` escaped, so no text can become a tag;
     - start and end tags whose name is allowed where they stand (HTML
       elements outside <svg>, SVG elements inside it), with only the
       attributes on SafeAttributes, each re-quoted with double quotes;
     - nothing else. Comments, CDATA, doctypes and processing instructions
       are dropped; an unknown tag is dropped but its text kept; the
       raw-text elements (script, style, iframe, textarea, ...) are dropped
       with their content; a tag cut off by the end of input is dropped,
       as a browser drops it.

   The output is also BALANCED. A stack of open elements is kept: an end
   tag closes everything opened after its element, a stray end tag is
   dropped, and whatever is still open when the body ends is closed there.
   The page shell's sources footer follows the body, and an unclosed
   <div>, <td> or <details> would otherwise have swallowed it.

   URL attributes (href, src, cite) are decoded the way a browser decodes
   them -- character references, tab/CR/LF removed, C0 and space trimmed,
   case folded -- and kept only for http(s), mailto and tel (src: http(s)
   and raster data:image), or for a relative URL. A style attribute is
   kept only when it cannot import, call or escape anything, nor lift
   content out of the flow to hide or cover the footer.

   Because the output contains no raw-text element, no comment and no `<`
   outside a tag, a browser tokenises it exactly as this function did:
   what was checked is what runs. Every loop here is linear in its input:
   the body is model output and may be large. *)

const
  { Lower-case names, space-delimited so InNameList can match whole words.
    `svg` is how SVG is entered; inside it only SvgElements apply, so no
    HTML element can break out of it into a context this function did not
    track. }
  HtmlElements =
    ' a abbr address article aside b bdi bdo blockquote br caption cite' +
    ' code col colgroup data dd del details dfn div dl dt em figcaption' +
    ' figure footer h1 h2 h3 h4 h5 h6 header hgroup hr i img ins kbd li' +
    ' main mark meter nav ol p pre progress q rp rt ruby s samp section' +
    ' small span strong sub summary sup table tbody td tfoot th thead time' +
    ' tr u ul var wbr svg ';

  { Inline SVG for charts -- shapes, text and tooltips only. No <use>,
    <image>, <foreignObject>, <animate>/<set> or <script>/<style>. }
  SvgElements =
    ' svg g path rect circle ellipse line polyline polygon text tspan' +
    ' title desc defs lineargradient radialgradient stop a ';

  { HTML void elements on HtmlElements: never pushed, never closed. }
  VoidElements = ' br hr img wbr col ';

  (* Dropped together with everything up to their end tag. These are the
     elements a browser reads as raw text (or never shows), so their
     content is not markup and must not be passed through as if it were.
     `title` only outside <svg>: inside, it is a chart's tooltip. *)
  RawTextElements =
    ' script style iframe noembed noframes noscript xmp textarea title' +
    ' template plaintext ';

  SafeAttributes =
    ' class id title lang dir role style' +
    ' align alt border cellpadding cellspacing cite colspan datetime' +
    ' headers height href hreflang loading decoding open rel reversed' +
    ' rowspan scope span src start target type valign value width abbr' +
    ' min max low high optimum' +
    { SVG presentation; the HTML parser restores viewBox etc. }
    ' viewbox xmlns x y x1 y1 x2 y2 cx cy r rx ry d dx dy points fill' +
    ' fill-opacity fill-rule clip-rule stroke stroke-width stroke-opacity' +
    ' stroke-dasharray stroke-linecap stroke-linejoin opacity transform' +
    ' text-anchor dominant-baseline font-size font-family font-weight' +
    ' offset stop-color stop-opacity gradientunits gradienttransform' +
    ' preserveaspectratio ';

  { Deeper than this, start tags are dropped (their text kept): it bounds
    the end-tag search, and a browser flattens such trees anyway. }
  MaxOpenElements = 256;

type
  (* An output buffer that grows by doubling, so building the result is
     linear however many pieces it is made of. *)
  TSanBuf = record
    S:   string;
    Len: Integer;
  end;

procedure BufAdd(var B: TSanBuf; const Piece: string);
var
  N, Cap: Integer;
begin
  N := Length(Piece);
  if N = 0 then Exit;
  Cap := Length(B.S);
  if B.Len + N > Cap then
  begin
    if Cap < 64 then Cap := 64;
    while B.Len + N > Cap do Cap := Cap * 2;
    SetLength(B.S, Cap);
  end;
  Move(Piece[1], B.S[B.Len + 1], N * SizeOf(Char));
  Inc(B.Len, N);
end;

procedure BufAddChar(var B: TSanBuf; C: Char);
var
  Cap: Integer;
begin
  Cap := Length(B.S);
  if B.Len + 1 > Cap then
  begin
    if Cap < 64 then Cap := 64 else Cap := Cap * 2;
    SetLength(B.S, Cap);
  end;
  Inc(B.Len);
  B.S[B.Len] := C;
end;

function BufText(const B: TSanBuf): string;
begin
  Result := Copy(B.S, 1, B.Len);
end;

function IsHtmlSpace(C: Char): Boolean;
begin
  { The spec's ASCII whitespace: tab, LF, FF, CR, space. }
  Result := CharInSet(C, [#9, #10, #12, #13, ' ']);
end;

function IsAsciiAlpha(C: Char): Boolean;
begin
  Result := CharInSet(C, ['a'..'z', 'A'..'Z']);
end;

function InNameList(const List, Name: string): Boolean;
begin
  Result := (Name <> '') and (Pos(' ' + Name + ' ', List) > 0);
end;

type
  TSanAttr = record
    Name:     string;   { lower-cased }
    Value:    string;   { raw, references undecoded -- as the browser sees it }
    HasValue: Boolean;
  end;
  TSanAttrArray = array of TSanAttr;

(* Tokenise one tag starting at S[P], the first character after `<` (or
   after `</`). Returns False when the input ends inside the tag -- the
   spec's eof-in-tag, where the browser emits nothing. NextPos is the
   index after the closing `>`; Attrs holds AttrCount entries. *)
function ScanTag(const S: string; P: Integer; out Name: string;
  out Attrs: TSanAttrArray; out AttrCount: Integer; out SelfClosing: Boolean;
  out NextPos: Integer): Boolean;
var
  N, Start_: Integer;
  Quote: Char;
  A: TSanAttr;
begin
  Result := False;
  N := Length(S);
  SetLength(Attrs, 0);
  AttrCount := 0;
  SelfClosing := False;
  NextPos := N + 1;

  { Tag name: up to whitespace, `/` or `>`. }
  Start_ := P;
  while (P <= N) and not IsHtmlSpace(S[P]) and (S[P] <> '/') and
        (S[P] <> '>') do
    Inc(P);
  Name := LowerCase(Copy(S, Start_, P - Start_));

  repeat
    { Before an attribute name, whitespace and `/` are both separators.
      `/` directly before `>` is the self-closing flag. }
    while (P <= N) and (IsHtmlSpace(S[P]) or (S[P] = '/')) do
    begin
      if (S[P] = '/') and (P < N) and (S[P + 1] = '>') then
        SelfClosing := True;
      Inc(P);
    end;
    if P > N then Exit;
    if S[P] = '>' then
    begin
      NextPos := P + 1;
      Result := True;
      Exit;
    end;

    { Attribute name: the first character is taken whatever it is (an `=`
      here starts a name), then up to whitespace, `/`, `>` or `=`. }
    Start_ := P;
    Inc(P);
    while (P <= N) and not IsHtmlSpace(S[P]) and (S[P] <> '/') and
          (S[P] <> '>') and (S[P] <> '=') do
      Inc(P);
    A.Name := LowerCase(Copy(S, Start_, P - Start_));
    A.Value := '';
    A.HasValue := False;

    while (P <= N) and IsHtmlSpace(S[P]) do Inc(P);
    if (P <= N) and (S[P] = '=') then
    begin
      Inc(P);
      while (P <= N) and IsHtmlSpace(S[P]) do Inc(P);
      if P > N then Exit;
      A.HasValue := True;
      if CharInSet(S[P], ['"', '''']) then
      begin
        Quote := S[P];
        Inc(P);
        Start_ := P;
        while (P <= N) and (S[P] <> Quote) do Inc(P);
        if P > N then Exit;           { unterminated quote: eof-in-tag }
        A.Value := Copy(S, Start_, P - Start_);
        Inc(P);
        { No separator is needed after a quoted value: the next attribute
          may follow at once, so the loop goes straight back round. }
      end
      else if S[P] <> '>' then
      begin
        Start_ := P;
        while (P <= N) and not IsHtmlSpace(S[P]) and (S[P] <> '>') do
          Inc(P);
        A.Value := Copy(S, Start_, P - Start_);
      end;
    end;

    if AttrCount = Length(Attrs) then
      SetLength(Attrs, 2 * AttrCount + 4);
    Attrs[AttrCount] := A;
    Inc(AttrCount);
  until False;
end;

function CheckChar(Code: Integer): Char;
begin
  if (Code > 0) and (Code < 128) then
    Result := Chr(Code)
  else
    Result := '_';
end;

(* A copy of an attribute value as the browser will act on it, reduced to
   what the safety checks need: character references decoded (numeric with
   or without `;`, and the named ones that spell URL punctuation), every
   non-ASCII character and NUL turned into `_` so it can never pass for a
   scheme letter or a delimiter, and ASCII lower-cased. A reference it
   does not know stays as a literal `&`, which the checks treat as
   suspect. Decoding only shrinks, so the result fits in Length(V). *)
function DecodeForCheck(const V: string): string;
var
  I, N, J, K, CP: Integer;
  Hex, Big, Digits: Boolean;
  Ref: string;
  C: Char;
begin
  N := Length(V);
  SetLength(Result, N);
  K := 0;
  I := 1;
  while I <= N do
  begin
    C := V[I];
    if (C = '&') and (I < N) and (V[I + 1] = '#') then
    begin
      J := I + 2;
      Hex := (J <= N) and CharInSet(V[J], ['x', 'X']);
      if Hex then Inc(J);
      CP := 0;
      Big := False;
      Digits := False;
      while (J <= N) and
            ((Hex and CharInSet(V[J], ['0'..'9', 'a'..'f', 'A'..'F'])) or
             ((not Hex) and CharInSet(V[J], ['0'..'9']))) do
      begin
        Digits := True;
        if not Big then
        begin
          if Hex then
            CP := CP * 16 + StrToInt('$' + V[J])
          else
            CP := CP * 10 + Ord(V[J]) - Ord('0');
          if CP > $10FFFF then Big := True;
        end;
        Inc(J);
      end;
      if not Digits then
      begin
        Inc(K);
        Result[K] := '&';             { "&#" with no digits is literal }
        Inc(I);
        Continue;
      end;
      if (J <= N) and (V[J] = ';') then Inc(J);
      Inc(K);
      if Big then Result[K] := '_' else Result[K] := CheckChar(CP);
      I := J;
      Continue;
    end;

    if C = '&' then
    begin
      J := I + 1;
      while (J <= N) and CharInSet(V[J], ['a'..'z', 'A'..'Z', '0'..'9']) do
        Inc(J);
      if (J <= N) and (V[J] = ';') and (J - I <= 12) then
      begin
        Ref := Copy(V, I + 1, J - I - 1);
        { Names are case-sensitive in HTML. }
        if Ref = 'colon' then C := ':'
        else if Ref = 'Tab' then C := #9
        else if Ref = 'NewLine' then C := #10
        else if Ref = 'sol' then C := '/'
        else if Ref = 'quest' then C := '?'
        else if Ref = 'num' then C := '#'
        else if Ref = 'period' then C := '.'
        else if Ref = 'lpar' then C := '('
        else if Ref = 'rpar' then C := ')'
        else if Ref = 'bsol' then C := '\'
        else if Ref = 'commat' then C := '@'
        else if (Ref = 'amp') or (Ref = 'AMP') then C := '&'
        else if (Ref = 'quot') or (Ref = 'QUOT') then C := '"'
        else if Ref = 'apos' then C := ''''
        else if (Ref = 'lt') or (Ref = 'LT') then C := '<'
        else if (Ref = 'gt') or (Ref = 'GT') then C := '>'
        else C := #0;
        if C <> #0 then
        begin
          Inc(K);
          Result[K] := C;
          I := J + 1;
          Continue;
        end;
      end;
      Inc(K);
      Result[K] := '&';
      Inc(I);
      Continue;
    end;

    Inc(K);
    if (Ord(C) >= 128) or (C = #0) then
      Result[K] := '_'
    else
      Result[K] := C;
    Inc(I);
  end;
  SetLength(Result, K);
  Result := LowerCase(Result);
end;

(* Is V safe as a URL attribute? Mirrors the URL parser: tab, CR and LF are
   removed anywhere, C0 controls and space are trimmed from the ends, and
   the scheme is everything before the first `:` that comes ahead of any
   `/`, `?` or `#`. An allowlisted scheme or no scheme at all passes;
   anything else -- javascript:, vbscript:, data:text/html, an unknown
   scheme -- fails. So does a `&` left undecoded in the scheme part, since
   the browser may know a reference this function does not. *)
function SafeURL(const V: string; AllowDataImage: Boolean): Boolean;
var
  D, T, Scheme, Rest: string;
  I, K, First, Last, Cut: Integer;
begin
  D := DecodeForCheck(V);
  SetLength(T, Length(D));
  K := 0;
  for I := 1 to Length(D) do
    if not CharInSet(D[I], [#9, #10, #13]) then
    begin
      Inc(K);
      T[K] := D[I];
    end;
  First := 1;
  while (First <= K) and (T[First] <= ' ') do Inc(First);
  Last := K;
  while (Last >= First) and (T[Last] <= ' ') do Dec(Last);
  T := Copy(T, First, Last - First + 1);

  Cut := 0;
  for I := 1 to Length(T) do
    if CharInSet(T[I], [':', '/', '?', '#', '\']) then
    begin
      Cut := I;
      Break;
    end;

  if (Cut = 0) or (T[Cut] <> ':') then
  begin
    { Relative: a path, a query or a fragment. }
    if Cut = 0 then Cut := Length(T) + 1;
    Result := Pos('&', Copy(T, 1, Cut - 1)) = 0;
    Exit;
  end;

  Scheme := Copy(T, 1, Cut - 1);
  Rest := Copy(T, Cut + 1, MaxInt);
  Result := (Scheme = 'http') or (Scheme = 'https') or
            ((not AllowDataImage) and
             ((Scheme = 'mailto') or (Scheme = 'tel')));
  if (not Result) and AllowDataImage and (Scheme = 'data') then
    Result := HasPrefix(Rest, 'image/png') or HasPrefix(Rest, 'image/jpeg') or
              HasPrefix(Rest, 'image/gif') or HasPrefix(Rest, 'image/webp') or
              HasPrefix(Rest, 'image/avif');
end;

(* One declaration of a style attribute, Prop and Value lower-cased with
   all whitespace removed. False for the ones that take content out of
   the flow or out of sight -- which is how a body would hide or cover the
   page's sources footer -- and for negative margins, which pull it under
   the body. *)
function SafeDeclaration(const Prop, Value: string): Boolean;
begin
  Result := not ((Prop = 'position') or (Prop = 'z-index') or
                 (Prop = 'transform') or (Prop = 'translate') or
                 (Prop = 'rotate') or (Prop = 'scale') or
                 (Prop = 'inset') or (Prop = 'visibility') or
                 (Prop = 'content-visibility') or (Prop = 'zoom') or
                 ((Prop = 'display') and (Value = 'none')) or
                 (HasPrefix(Prop, 'overflow') and (Value = 'visible')) or
                 (HasPrefix(Prop, 'margin') and (Pos('-', Value) > 0)));
end;

(* Is V safe as a style attribute? Pages are script-free and offline, so a
   declaration has no business importing, calling, binding or escaping:
   no url(), expression(), @import, behavior, -moz-binding, javascript:,
   CSS escapes or comments (which could split a banned word), and no
   undecoded `&`. Each declaration must also pass SafeDeclaration. Colour,
   size, alignment and the like pass. *)
function SafeStyle(const V: string): Boolean;
var
  D, Decl: string;
  I, Start_, Colon, K: Integer;
begin
  D := DecodeForCheck(V);
  Result := (Pos('&', D) = 0) and (Pos('\', D) = 0) and (Pos('/*', D) = 0) and
            (Pos('url(', D) = 0) and (Pos('expression', D) = 0) and
            (Pos('@import', D) = 0) and (Pos('behavior', D) = 0) and
            (Pos('binding', D) = 0) and (Pos('javascript', D) = 0) and
            (Pos('vbscript', D) = 0) and (Pos('image-set', D) = 0);
  if not Result then Exit;

  { Strip whitespace once, then walk the declarations. }
  SetLength(Decl, Length(D));
  K := 0;
  for I := 1 to Length(D) do
    if not IsHtmlSpace(D[I]) then
    begin
      Inc(K);
      Decl[K] := D[I];
    end;
  SetLength(Decl, K);
  D := Decl + ';';
  Start_ := 1;
  for I := 1 to Length(D) do
    if D[I] = ';' then
    begin
      Decl := Copy(D, Start_, I - Start_);
      Start_ := I + 1;
      if Decl = '' then Continue;
      Colon := Pos(':', Decl);
      if Colon = 0 then Continue;
      if not SafeDeclaration(Copy(Decl, 1, Colon - 1),
                             Copy(Decl, Colon + 1, MaxInt)) then
      begin
        Result := False;
        Exit;
      end;
    end;
end;

(* A rel that names `opener` gives the page a citation opens a handle back
   on this one; links open without it. *)
function SafeRel(const V: string): Boolean;
var
  D: string;
  I, Start_: Integer;
begin
  Result := True;
  D := DecodeForCheck(V) + ' ';
  Start_ := 1;
  for I := 1 to Length(D) do
    if IsHtmlSpace(D[I]) then
    begin
      if Copy(D, Start_, I - Start_) = 'opener' then
      begin
        Result := False;
        Exit;
      end;
      Start_ := I + 1;
    end;
end;

function IsAriaName(const Name: string): Boolean;
var
  I: Integer;
begin
  Result := HasPrefix(Name, 'aria-') and (Length(Name) > 5);
  if not Result then Exit;
  for I := 6 to Length(Name) do
    if not CharInSet(Name[I], ['a'..'z', '-']) then
    begin
      Result := False;
      Exit;
    end;
end;

function KeepAttribute(const A: TSanAttr): Boolean;
begin
  Result := InNameList(SafeAttributes, A.Name) or IsAriaName(A.Name);
  if not Result then Exit;
  if (A.Name = 'href') or (A.Name = 'cite') then
    Result := SafeURL(A.Value, False)
  else if A.Name = 'src' then
    Result := SafeURL(A.Value, True)
  else if A.Name = 'style' then
    Result := SafeStyle(A.Value)
  else if A.Name = 'rel' then
    Result := SafeRel(A.Value);
end;

procedure SerializeTag(var B: TSanBuf; const Name: string;
  const Attrs: TSanAttrArray; AttrCount: Integer; SelfClosing: Boolean);
var
  I: Integer;
begin
  BufAddChar(B, '<');
  BufAdd(B, Name);
  for I := 0 to AttrCount - 1 do
    if KeepAttribute(Attrs[I]) then
    begin
      BufAddChar(B, ' ');
      BufAdd(B, Attrs[I].Name);
      if Attrs[I].HasValue then
      begin
        BufAdd(B, '="');
        BufAdd(B, StringReplace(Attrs[I].Value, '"', '&quot;', [rfReplaceAll]));
        BufAddChar(B, '"');
      end;
    end;
  if SelfClosing then BufAdd(B, ' /');
  BufAddChar(B, '>');
end;

(* Index just past the end of a comment whose text starts at From: the
   first `--` followed by `>` or `!>`, or past the end of input. One
   forward search for `--`, so a body of many comments is linear. *)
function CommentEnd(const S: string; From: Integer): Integer;
var
  J, N: Integer;
begin
  N := Length(S);
  J := PosEx('--', S, From);
  while J > 0 do
  begin
    if (J + 2 <= N) and (S[J + 2] = '>') then
    begin
      Result := J + 3;
      Exit;
    end;
    if (J + 3 <= N) and (S[J + 2] = '!') and (S[J + 3] = '>') then
    begin
      Result := J + 4;
      Exit;
    end;
    J := PosEx('--', S, J + 1);
  end;
  Result := N + 1;
end;

{ Index just past the first `>` at or after From, or past the end. }
function BogusEnd(const S: string; From: Integer): Integer;
begin
  Result := PosEx('>', S, From);
  if Result = 0 then Result := Length(S) + 1 else Inc(Result);
end;

function SanitizeBodyHTML(const S: string): string;
var
  Src, Lower_, Name: string;
  N, I, J, K, Next_, AttrCount, Depth, SvgDepth: Integer;
  Attrs: TSanAttrArray;
  Open_: array of string;
  SelfClosing, InSvg: Boolean;
  Out_: TSanBuf;

  procedure CloseTo(Level: Integer);
  { Close the open elements above Level (0 closes them all). }
  begin
    while Depth > Level do
    begin
      BufAdd(Out_, '</');
      BufAdd(Out_, Open_[Depth - 1]);
      BufAddChar(Out_, '>');
      if Open_[Depth - 1] = 'svg' then Dec(SvgDepth);
      Dec(Depth);
    end;
  end;

begin
  { NUL is gone before anything looks at the input, so what is checked and
    what is written are the same characters. }
  Src := StringReplace(S, #0, '', [rfReplaceAll]);
  Lower_ := LowerCase(Src);   { ASCII-only, so indices line up with Src }
  N := Length(Src);
  Out_.S := '';
  Out_.Len := 0;
  SetLength(Open_, MaxOpenElements);
  Depth := 0;
  SvgDepth := 0;
  I := 1;
  while I <= N do
  begin
    if Src[I] <> '<' then
    begin
      J := I;
      while (J <= N) and (Src[J] <> '<') do Inc(J);
      BufAdd(Out_, Copy(Src, I, J - I));
      I := J;
      Continue;
    end;

    if I = N then
    begin
      BufAdd(Out_, '&lt;');
      Break;
    end;

    if Src[I + 1] = '!' then
    begin
      if Copy(Src, I, 4) = '<!--' then
      begin
        { `<!-->` and `<!--->` are whole comments. }
        if (I + 4 <= N) and (Src[I + 4] = '>') then I := I + 5
        else if Copy(Src, I + 4, 2) = '->' then I := I + 6
        else I := CommentEnd(Src, I + 4);
      end
      else if Copy(Src, I, 9) = '<![CDATA[' then
      begin
        J := PosEx(']]>', Src, I + 9);
        if J = 0 then I := N + 1 else I := J + 3;
      end
      else
        I := BogusEnd(Src, I + 2);    { doctype and other declarations }
      Continue;
    end;

    if Src[I + 1] = '?' then
    begin
      I := BogusEnd(Src, I + 2);
      Continue;
    end;

    if Src[I + 1] = '/' then
    begin
      if I + 2 > N then
      begin
        BufAdd(Out_, '&lt;/');
        Break;
      end;
      if Src[I + 2] = '>' then
      begin
        I := I + 3;
        Continue;
      end;
      if not IsAsciiAlpha(Src[I + 2]) then
      begin
        I := BogusEnd(Src, I + 2);
        Continue;
      end;
      if not ScanTag(Src, I + 2, Name, Attrs, AttrCount, SelfClosing,
                     Next_) then
        Break;
      { Close the innermost open element of that name, and everything
        opened inside it. Not open: a stray end tag, dropped. }
      K := Depth - 1;
      while (K >= 0) and (Open_[K] <> Name) do Dec(K);
      if K >= 0 then CloseTo(K);
      I := Next_;
      Continue;
    end;

    if not IsAsciiAlpha(Src[I + 1]) then
    begin
      { A `<` that starts no tag is text -- written escaped. }
      BufAdd(Out_, '&lt;');
      Inc(I);
      Continue;
    end;

    if not ScanTag(Src, I + 1, Name, Attrs, AttrCount, SelfClosing,
                   Next_) then
      Break;
    InSvg := SvgDepth > 0;

    if InNameList(RawTextElements, Name) and
       not (InSvg and ((Name = 'title') or (Name = 'desc'))) then
    begin
      { Skip to the matching end tag: `</name` followed by a character that
        ends a tag name. No end tag drops the rest -- the browser would have
        read all of it as this element's raw text. }
      I := Next_;
      repeat
        J := PosEx('</' + Name, Lower_, I);
        if J = 0 then Break;
        I := J + 2 + Length(Name);
        if (I > N) or IsHtmlSpace(Src[I]) or (Src[I] = '/') or
           (Src[I] = '>') then
          Break;
      until False;
      if (J = 0) or not ScanTag(Src, J + 2, Name, Attrs, AttrCount,
                                SelfClosing, Next_) then
        Break;
      I := Next_;
      Continue;
    end;

    I := Next_;
    if InSvg then
    begin
      if not InNameList(SvgElements, Name) then Continue;
      if SelfClosing then
      begin
        { Honoured in SVG: a whole element, nothing left open. }
        SerializeTag(Out_, Name, Attrs, AttrCount, True);
        Continue;
      end;
    end
    else
    begin
      if not InNameList(HtmlElements, Name) then Continue;
      if InNameList(VoidElements, Name) then
      begin
        SerializeTag(Out_, Name, Attrs, AttrCount, False);
        Continue;
      end;
      { `/>` on an HTML element is ignored by the browser: it stays open,
        so it is written plainly and tracked as open. }
      if SelfClosing and (Name = 'svg') then
      begin
        SerializeTag(Out_, Name, Attrs, AttrCount, False);
        BufAdd(Out_, '</svg>');
        Continue;
      end;
    end;
    if Depth >= MaxOpenElements then Continue;
    SerializeTag(Out_, Name, Attrs, AttrCount, False);
    Open_[Depth] := Name;
    Inc(Depth);
    if Name = 'svg' then Inc(SvgDepth);
  end;
  CloseTo(0);
  Result := BufText(Out_);
end;

(* Run the sanitiser again over the body of a rendered page: from just
   after the shell's `<div class="pg-body">` (the first one -- the head
   above it is all escaped text) to the `</div>` that closes it, the last
   one before the `<div class="pg-src">` footer (the LAST footer marker,
   since a sanitised body may itself contain that markup). The shell's own
   `</div>` stays outside, so the body's balancing cannot spend it. A
   document without that shape is sanitised whole, which loses its styling
   but keeps it inert. *)
function ResanitizeRenderedPage(const Doc: string): string;
const
  BodyMark = '<div class="pg-body">';
  SrcMark  = '<div class="pg-src">';
var
  B, F, E, K: Integer;
begin
  B := Pos(BodyMark, Doc);
  F := 0;
  K := PosEx(SrcMark, Doc, 1);
  while K > 0 do
  begin
    F := K;
    K := PosEx(SrcMark, Doc, K + 1);
  end;
  E := 0;
  if (B > 0) and (F > B) then
  begin
    K := PosEx('</div>', Doc, B);
    while (K > 0) and (K < F) do
    begin
      E := K;
      K := PosEx('</div>', Doc, K + 1);
    end;
  end;
  if (B = 0) or (E = 0) then
  begin
    Result := SanitizeBodyHTML(Doc);
    Exit;
  end;
  B := B + Length(BodyMark);
  Result := Copy(Doc, 1, B - 1) + SanitizeBodyHTML(Copy(Doc, B, E - B)) +
            Copy(Doc, E, MaxInt);
end;

{ --------------------------------------------------------------- renderer -- }

function HtmlEscape(const S: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
    case S[I] of
      '&': Result := Result + '&amp;';
      '<': Result := Result + '&lt;';
      '>': Result := Result + '&gt;';
      '"': Result := Result + '&quot;';
      '''': Result := Result + '&#39;';
      else Result := Result + S[I];
    end;
end;

const
  { The page shell. Colours are CSS variables with retro-neutral defaults so
    the same document reads correctly whether it is opened inside the desktop
    (which overrides them per style) or on its own. }
  PageCSS =
    ':root{--pg-bg:#fff;--pg-fg:#111;--pg-muted:#555;--pg-rule:#c8c8c8;' +
    '--pg-accent:#000080;--pg-face:#f2f2f2;}' +
    'html{background:var(--pg-face);}' +
    'body{margin:0;padding:0;background:var(--pg-face);color:var(--pg-fg);' +
    'font:13px/1.55 "MS Sans Serif",Tahoma,Geneva,Verdana,sans-serif;}' +
    '.pg-doc{max-width:44rem;margin:0 auto;background:var(--pg-bg);' +
    'padding:1.25rem 1.5rem 0;min-height:100vh;box-sizing:border-box;}' +
    '.pg-head{border-bottom:2px solid var(--pg-rule);padding-bottom:.5rem;' +
    'margin-bottom:1rem;}' +
    '.pg-head h1{font-size:1.35rem;margin:0 0 .15rem;}' +
    '.pg-q{color:var(--pg-muted);font-size:.8rem;}' +
    '.pg-body h2{font-size:1.05rem;margin:1.4rem 0 .4rem;' +
    'border-bottom:1px solid var(--pg-rule);padding-bottom:.15rem;}' +
    '.pg-body h3{font-size:.95rem;margin:1rem 0 .3rem;}' +
    '.pg-body a{color:var(--pg-accent);}' +
    '.pg-body table{border-collapse:collapse;width:100%;margin:.7rem 0;' +
    'font-size:.85rem;display:block;overflow-x:auto;}' +
    '.pg-body th,.pg-body td{border:1px solid var(--pg-rule);padding:.3rem .5rem;' +
    'text-align:left;vertical-align:top;}' +
    '.pg-body th{background:var(--pg-face);}' +
    '.pg-body pre{background:var(--pg-face);border:1px solid var(--pg-rule);' +
    'padding:.5rem;overflow-x:auto;font-size:.8rem;}' +
    '.pg-body img{max-width:100%;height:auto;}' +
    '.pg-body blockquote{margin:.7rem 0;padding-left:.75rem;' +
    'border-left:3px solid var(--pg-rule);color:var(--pg-muted);}' +
    '.pg-src{margin-top:2rem;border-top:2px solid var(--pg-rule);' +
    'padding:.6rem 0 1.25rem;font-size:.78rem;color:var(--pg-muted);}' +
    '.pg-src b{color:var(--pg-fg);letter-spacing:.04em;}' +
    '.pg-src ol{margin:.4rem 0 0;padding-left:1.4rem;}' +
    '.pg-src li{margin:.15rem 0;}' +
    '.pg-src a{color:var(--pg-accent);word-break:break-all;}' +
    '.pg-ungrounded{border:1px solid #a00;background:#fff4f4;color:#7a0000;' +
    'padding:.5rem .7rem;margin:.6rem 0 0;}';

function RenderDocument(const Title, Query: string; Kind: TPageKind;
  const BodyHTML: string; const Sources: TPageSourceArray): string;
var
  S, Href, Label_: string;
  I: Integer;
begin
  S := '<!DOCTYPE html>'#10 +
       '<html lang="en"><head><meta charset="utf-8">' +
       '<meta name="viewport" content="width=device-width,initial-scale=1">' +
       '<title>' + HtmlEscape(Title) + '</title>' +
       '<style>' + PageCSS + '</style></head><body><div class="pg-doc">'#10;

  S := S + '<div class="pg-head"><h1>' + HtmlEscape(Title) + '</h1>';
  if Trim(Query) <> '' then
    S := S + '<div class="pg-q">' + HtmlEscape(Query) + '</div>';
  S := S + '</div>'#10;

  S := S + '<div class="pg-body">'#10 + SanitizeBodyHTML(BodyHTML) + #10'</div>'#10;

  { The footer is written here, always, from the stored source list -- it is
    not part of anything the model emitted and cannot be suppressed by it. }
  S := S + '<div class="pg-src"><b>SOURCES</b>';
  if Length(Sources) = 0 then
    S := S + '<div class="pg-ungrounded">This page could not be grounded in ' +
             'any source. Treat it as unverified.</div>'
  else
  begin
    S := S + ' &mdash; ' + IntToStr(Length(Sources));
    if Length(Sources) = 1 then S := S + ' source' else S := S + ' sources';
    S := S + '<ol>';
    for I := 0 to High(Sources) do
    begin
      Href   := Trim(Sources[I].URL);
      Label_ := Trim(Sources[I].Title);
      if Label_ = '' then Label_ := Href;
      { Only http(s) become links. A workspace path is shown as plain text --
        turning it into a file:// link from inside the desktop's origin is
        neither useful nor safe. }
      if HasPrefix(LowerCase(Href), 'http://') or
         HasPrefix(LowerCase(Href), 'https://') then
        S := S + '<li><a href="' + HtmlEscape(Href) +
             '" rel="noopener noreferrer nofollow" target="_blank">' +
             HtmlEscape(Label_) + '</a></li>'
      else if Href <> '' then
        S := S + '<li>' + HtmlEscape(Label_) + ' <span>(' + HtmlEscape(Href) +
             ')</span></li>'
      else
        S := S + '<li>' + HtmlEscape(Label_) + '</li>';
    end;
    S := S + '</ol>';
  end;
  S := S + '<div>' + HtmlEscape(PageKindToStr(Kind)) + ' page generated ' +
       HtmlEscape(NowIsoUtc) + ' by PasClaw</div>';
  S := S + '</div>'#10;

  Result := S + '</div></body></html>'#10;
end;

{ ------------------------------------------------------------------ store -- }

function NextPageId: string;
var
  Rec: TSearchRec;
  Max_, N: Integer;
begin
  Max_ := 0;
  if FindFirst(JoinPath(PagesRoot, 'P*'), faAnyFile, Rec) = 0 then
    try
      repeat
        if (Rec.Attr and faDirectory) = 0 then Continue;
        if not IsPageId(Rec.Name) then Continue;
        N := StrToIntDef(Copy(Rec.Name, 2, MaxInt), 0);
        if N > Max_ then Max_ := N;
      until FindNext(Rec) <> 0;
    finally
      FindClose(Rec);
    end;
  Result := 'P' + Format('%.4d', [Max_ + 1]);
end;

function ParseSources(const JSONArray: string): TPageSourceArray;
var
  Arr: TJsonArray;
  Obj: TJsonObject;
  I, N: Integer;
begin
  SetLength(Result, 0);
  if Trim(JSONArray) = '' then Exit;
  try
    Arr := TJsonArray.Parse(JSONArray);
  except
    Exit;   { an unparseable source list means ungrounded, not a crash }
  end;
  try
    SetLength(Result, Arr.Count);
    N := 0;
    for I := 0 to Arr.Count - 1 do
    begin
      Obj := Arr.ItemObject(I);
      if Obj = nil then Continue;
      Result[N].Title := Obj.GetStr('title', '');
      Result[N].URL   := Obj.GetStr('url', '');
      if (Result[N].Title = '') and (Result[N].URL = '') then Continue;
      Inc(N);
    end;
    SetLength(Result, N);
  finally
    Arr.Free;
  end;
end;

function SavePage(const Title, Query: string; Kind: TPageKind;
  const BodyHTML: string; const Sources: TPageSourceArray;
  out Err: string): string;
var
  Id, Dir, T: string;
  Obj, Item: TJsonObject;
  Arr: TJsonArray;
  I: Integer;
begin
  Err := '';
  Result := '';
  EnsureDir(PagesRoot);
  Id  := NextPageId;
  Dir := JoinPath(PagesRoot, Id);
  if not EnsureDir(Dir) then
  begin
    Err := 'could not create ' + Dir;
    Exit;
  end;

  T := Trim(Title);
  if T = '' then T := Trim(Query);
  if T = '' then T := 'Untitled page';

  WriteFileText(JoinPath(Dir, 'index.html'),
    RenderDocument(T, Query, Kind, BodyHTML, Sources));

  Obj := TJsonObject.Create;
  try
    Obj.PutStr('id', Id);
    Obj.PutStr('title', T);
    Obj.PutStr('query', Query);
    Obj.PutStr('kind', PageKindToStr(Kind));
    Obj.PutStr('created', NowIsoUtc);
    Arr := TJsonArray.Create;
    for I := 0 to High(Sources) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('title', Sources[I].Title);
      Item.PutStr('url', Sources[I].URL);
      Arr.AddObject(Item);
    end;
    Obj.PutArray('sources', Arr);
    WriteFileText(JoinPath(Dir, 'page.json'), Obj.ToJSON);
  finally
    Obj.Free;
  end;
  Result := Id;
end;

function LoadPage(const Id: string; out Info: TPageInfo): Boolean;
var
  Dir: string;
  Obj, Item: TJsonObject;
  Arr: TJsonArray;
  I: Integer;
begin
  Result := False;
  FillChar(Info, SizeOf(Info), 0);
  Info.Id := ''; Info.Title := ''; Info.Query := ''; Info.Created := '';
  Info.Path := '';
  SetLength(Info.Sources, 0);

  Dir := PageDir(Id);
  if (Dir = '') or not DirectoryExists(Dir) then Exit;
  Info.Id   := UpperCase(Id);
  Info.Path := JoinPath(Dir, 'index.html');
  Info.Title := Info.Id;
  Info.Kind := pkSearch;

  if FileExists(JoinPath(Dir, 'page.json')) then
    try
      Obj := TJsonObject.Parse(ReadFileText(JoinPath(Dir, 'page.json')));
      try
        Info.Title   := Obj.GetStr('title', Info.Id);
        Info.Query   := Obj.GetStr('query', '');
        Info.Kind    := StrToPageKind(Obj.GetStr('kind', 'search'));
        Info.Created := Obj.GetStr('created', '');
        Arr := Obj.ChildArray('sources');
        if Arr <> nil then
        begin
          SetLength(Info.Sources, Arr.Count);
          for I := 0 to Arr.Count - 1 do
          begin
            Item := Arr.ItemObject(I);
            if Item = nil then Continue;
            Info.Sources[I].Title := Item.GetStr('title', '');
            Info.Sources[I].URL   := Item.GetStr('url', '');
          end;
        end;
      finally
        Obj.Free;
      end;
    except
      { keep the defaults }
    end;
  Result := True;
end;

function GetPage(const Id: string; out Info: TPageInfo): Boolean;
begin
  Result := LoadPage(Id, Info);
end;

function ListPages: TPageInfoArray;
var
  Rec: TSearchRec;
  Names: TStringList;
  I, N: Integer;
  Info: TPageInfo;
begin
  SetLength(Result, 0);
  Names := TStringList.Create;
  try
    Names.Sorted := True;
    if FindFirst(JoinPath(PagesRoot, 'P*'), faAnyFile, Rec) = 0 then
      try
        repeat
          if (Rec.Attr and faDirectory) = 0 then Continue;
          if IsPageId(Rec.Name) then Names.Add(Rec.Name);
        until FindNext(Rec) <> 0;
      finally
        FindClose(Rec);
      end;
    SetLength(Result, Names.Count);
    N := 0;
    { Newest first -- this is a history list. }
    for I := Names.Count - 1 downto 0 do
      if LoadPage(Names[I], Info) then
      begin
        Result[N] := Info;
        Inc(N);
      end;
    SetLength(Result, N);
  finally
    Names.Free;
  end;
end;

function DeletePage(const Id: string; out Err: string): Boolean;
var
  Dir: string;
begin
  Err := '';
  Dir := PageDir(Id);
  if (Dir = '') or not DirectoryExists(Dir) then
  begin
    Err := 'no such page: ' + Id;
    Exit(False);
  end;
  DeleteFile(JoinPath(Dir, 'index.html'));
  DeleteFile(JoinPath(Dir, 'page.json'));
  Result := RemoveDir(Dir);
  if not Result then
    Err := 'could not remove ' + Dir;
end;


(* Insert the SDK tag before </body>, once.

   Anchored to the LAST closing tag, case-insensitively: a document that
   quotes "</body>" in its own prose -- a page about HTML, which this
   feature will produce sooner or later -- must not get a script spliced
   into the middle of it. *)
function WithSDKTag(const Doc: string): string;
const
  Tag = '<script src="pasclaw.js"></scr' + 'ipt>';
var
  P, At: Integer;
  Low_: string;
begin
  Result := Doc;
  if Pos('pasclaw.js', LowerCase(Doc)) > 0 then Exit;
  Low_ := LowerCase(Doc);
  P := 0;
  At := 1;
  repeat
    At := PosEx('</body>', Low_, At);
    if At = 0 then Break;
    P := At;
    Inc(At, 7);
  until False;
  if P <= 0 then
  begin
    { No closing tag to anchor to -- append rather than drop the tag. }
    Result := Doc + sLineBreak + Tag;
    Exit;
  end;
  Result := Copy(Doc, 1, P - 1) + Tag + sLineBreak + Copy(Doc, P, MaxInt);
end;

function PromotePage(const PageId, PreferredName: string;
  out Err: string): string;
begin
  Result := PromotePage(PageId, PreferredName, '', Err);
end;

function PromotePage(const PageId, PreferredName, ATitle: string;
  out Err: string): string;
var
  Info: TPageInfo;
  Doc, Slug, Title: string;
  App: TAppInfo;
begin
  Result := '';
  Err := '';
  if not GetPage(PageId, Info) then
  begin
    Err := 'no such page: ' + PageId;
    Exit;
  end;
  if not FileExists(Info.Path) then
  begin
    Err := 'that page has no rendered document';
    Exit;
  end;
  Doc := ReadFileText(Info.Path);
  if Trim(Doc) = '' then
  begin
    Err := 'that page is empty';
    Exit;
  end;

  { The caller's title wins: for a generated page the page's own title is
    the question it answered, which makes a poor name for software. }
  Title := Trim(ATitle);
  if Title = '' then Title := Trim(Info.Title);
  if Title = '' then Title := Trim(Info.Query);
  if Title = '' then Title := 'Page ' + PageId;

  Slug := CreateProject(Title, PreferredName, Info.Query, Err);
  if Slug = '' then Exit;

  (* The body is sanitised again on the way out. The app this becomes runs
     inline script, so the page CSP that kept a stored page inert does not
     come with it -- and a page saved before the sanitiser last changed was
     cleaned by an older, weaker one. *)
  try
    WriteFileText(JoinPath(ProjectAppDir(Slug), 'index.html'),
      WithSDKTag(ResanitizeRenderedPage(Doc)));
  except
    on E: Exception do
    begin
      Err := 'could not write the app: ' + E.Message;
      Exit;
    end;
  end;

  App.Project := Slug;
  App.Name    := Title;
  App.Kind    := akHtml;
  App.Entry   := 'index.html';
  App.Run     := '';
  App.Build   := '';
  App.Width   := 720;
  App.Height  := 560;
  App.Icon    := 'Document';
  App.Network := '';
  App.EnvKeys := '';
  if not WriteApp(Slug, App, Err) then Exit;

  Result := Slug;
end;

end.
