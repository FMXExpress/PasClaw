unit PasClaw.KB.PDF.Parser;

(*
  PasClaw.KB.PDF.Parser - port of the upstream pdftotext PDF parser
  (https://github.com/FMXExpress/pdftotext), brought in here at the
  author's explicit request to give the KB ingest pipeline native PDF
  support without an external dependency.

  Handles: PDF text streams (with /FlateDecode), per-font /ToUnicode
  CMaps for Type0/CID + simple fonts (beginbfchar / beginbfrange),
  resource font tables (BT/ET blocks), CP1252 byte fallback, PDF
  string escapes (octal, hex, UTF-16BE BOM), and metadata extraction
  (/Title, /Author, /Creator, /Producer, page count).
*)

{ Use delphiunicode under FPC so that `string` is UnicodeString and `Char` is
  WideChar, matching Delphi semantics (required for /ToUnicode decoding). }
{$IFDEF FPC}{$mode delphiunicode}{$H+}{$ENDIF}

interface

uses
{$IFDEF FPC}
  Classes, SysUtils, StrUtils, Character,
  Generics.Collections, Generics.Defaults,
  PasClaw.KB.PDF.Compat;
{$ELSE}
  System.Classes, System.SysUtils, System.RegularExpressions,
  System.Generics.Collections, System.IOUtils, System.StrUtils, System.Character,
  PasClaw.KB.PDF.Compat;
{$ENDIF}

type
  TPDFMetadata = record
    Title: string;
    Author: string;
    Creator: string;
    Producer: string;
    PageCount: Integer;
    CharCount: Integer;
    WordCount: Integer;
  end;

  { Per-font /ToUnicode mapping. For Type0/CID fonts (Identity-H) character
    codes are two bytes wide; for simple fonts they are a single byte. The
    ToUni map translates a character code into the actual Unicode string. }
  TFontInfo = class
  public
    TwoByte: Boolean;
    ToUni: TDictionary<Integer, string>;
    constructor Create;
    destructor Destroy; override;
  end;

  { A font's glyph widths, in thousandths of the text size: /FirstChar and
    /Widths for a simple font, the descendant's /W and /DW for a Type0 (CID)
    one. Only to know where a run of text ends on its line. }
  TFontWidths = class
  public
    CID: Boolean;
    FirstChar: Integer;
    Widths: TArray<Double>;
    CIDW: TDictionary<Integer, Double>;
    DW: Double;
    Missing: Double;
    constructor Create;
    destructor Destroy; override;
    { The advance of Raw's character codes, in thousandths of the size. }
    function Advance(const Raw: string): Double;
  end;

  { Where a BT block's text sits, in text space: the first shown string's
    start, the last one's end, and the text size. Valid only when the block
    placed its text with Tm (Word's way: every run in its own BT block at
    an absolute position). }
  TTextGeo = record
    Valid: Boolean;
    StartX, StartY, EndX, EndY, Size: Double;
  end;

  TPDFParser = class
  private
    class function BytesToString(const Bytes: TBytes): string; static;
    class function DecompressFlate(const InputBytes: TBytes): TBytes; static;
    class function GetPrecedingDictionary(const S: string; StreamIdx: Integer): string; static;
    class function DecodeHexPDFString(const HexStr: string): string; static;
    class function ParseTextOperators(const BlockS: string;
      const ResFontMap: TDictionary<string, Integer>;
      const Fonts: TObjectDictionary<Integer, TFontInfo>;
      const WidthMap: TDictionary<string, Integer>;
      const WidthFonts: TObjectDictionary<Integer, TFontWidths>;
      out Geo: TTextGeo): string; static;
    class procedure BuildFontWidths(const S: string;
      const ObjIndex: TDictionary<Integer, Integer>;
      const WidthFonts: TObjectDictionary<Integer, TFontWidths>); static;
    class function BuildWidthNameMap(const S: string;
      const WidthFonts: TObjectDictionary<Integer, TFontWidths>): TDictionary<string, Integer>; static;
    class function CollapseWhitespace(const Line: string): string; static;
    class function CleanText(const S: string): string; static;
    class function ExtractMetaValue(const S, Key: string): string; static;
    class function ExtractPageCount(const S: string): Integer; static;
    class function CountWords(const S: string): Integer; static;
    class function GetPageContentStreamIDs(const S: string; MaxPages: Integer; const PagesRange: string; out PageCounts: Integer): TList<Integer>; static;
    class function CP1252ByteToChar(B: Byte): Char; static;
    class function DecodePDFString(const S: string): string; static;
    class function HexToRawBytes(const HexStr: string): string; static;
    class function ParseToUnicodeCMap(const CMapStr: string): TDictionary<Integer, string>; static;
    class function BuildObjectIndex(const S: string): TDictionary<Integer, Integer>; static;
    class function GetObjectStreamData(const S: string; const Bytes: TBytes;
      const ObjIndex: TDictionary<Integer, Integer>; ObjID: Integer): TBytes; static;
    class procedure BuildFonts(const S: string; const Bytes: TBytes;
      const ObjIndex: TDictionary<Integer, Integer>;
      const Fonts: TObjectDictionary<Integer, TFontInfo>); static;
    class function BuildResourceFontMap(const S: string;
      const Fonts: TObjectDictionary<Integer, TFontInfo>): TDictionary<string, Integer>; static;
    class function DecodeStringBytes(const Raw: string; Font: TFontInfo): string; static;
  public
    class function IsPageInRange(const PageIdx: Integer; const RangeStr: string): Boolean; static;
    class function IsValidPDFHeader(const FilePath: string): Boolean; static;
    class function ExtractTextAndMetadata(const FilePath: string; out Text: string; out Meta: TPDFMetadata; const MaxPages: Integer = 0; const PagesRange: string = ''): Boolean;
  end;

implementation

{ TFontInfo }

constructor TFontInfo.Create;
begin
  inherited Create;
  TwoByte := False;
  ToUni := nil;
end;

destructor TFontInfo.Destroy;
begin
  if Assigned(ToUni) then
    ToUni.Free;
  inherited Destroy;
end;

{ TFontWidths }

constructor TFontWidths.Create;
begin
  inherited Create;
  CID := False;
  FirstChar := 0;
  Widths := nil;
  CIDW := nil;
  DW := 1000;
  Missing := 500;
end;

destructor TFontWidths.Destroy;
begin
  if Assigned(CIDW) then
    CIDW.Free;
  inherited Destroy;
end;

function TFontWidths.Advance(const Raw: string): Double;
var
  K, Code, Len: Integer;
  W: Double;
begin
  Result := 0;
  Len := Length(Raw);
  if CID then
  begin
    K := 1;
    while K + 1 <= Len do
    begin
      Code := (Ord(Raw[K]) shl 8) or Ord(Raw[K + 1]);
      if (CIDW = nil) or (not CIDW.TryGetValue(Code, W)) then
        W := DW;
      Result := Result + W;
      Inc(K, 2);
    end;
  end
  else
    for K := 1 to Len do
    begin
      Code := Ord(Raw[K]) - FirstChar;
      if (Code >= 0) and (Code < Length(Widths)) then
        Result := Result + Widths[Code]
      else
        Result := Result + Missing;
    end;
end;

{ ---- small readers for font dictionaries (widths only) ---- }

function IsPDFWS(C: Char): Boolean;
begin
  Result := CharInSet(C, [#0, #9, #10, #12, #13, #32]);
end;

{ The body of object ObjID: from its "N G obj" to its endobj, at most 64 KB. }
function PDFObjectText(const S: string; const ObjIndex: TDictionary<Integer, Integer>;
  ObjID: Integer): string;
var
  P, E: Integer;
begin
  Result := '';
  if not ObjIndex.TryGetValue(ObjID, P) then Exit;
  E := Pos('endobj', S, P);
  if (E = 0) or (E - P > 65536) then E := P + 65536;
  Result := Copy(S, P, E - P);
end;

{ Where the value of Key starts in T (after the key and blanks), or 0. The key
  must end there: /W is not /Widths. }
function PDFValuePos(const T, Key: string): Integer;
var
  P, Q: Integer;
begin
  Result := 0;
  P := Pos(Key, T);
  while P > 0 do
  begin
    Q := P + Length(Key);
    if (Q > Length(T)) or not CharInSet(T[Q], ['A'..'Z', 'a'..'z', '0'..'9']) then
    begin
      while (Q <= Length(T)) and IsPDFWS(T[Q]) do Inc(Q);
      Exit(Q);
    end;
    P := Pos(Key, T, P + 1);
  end;
end;

function PDFNumberAt(const T: string; var P: Integer; out V: Double): Boolean;
var
  Q, Code: Integer;
begin
  Result := False;
  while (P <= Length(T)) and IsPDFWS(T[P]) do Inc(P);
  Q := P;
  while (Q <= Length(T)) and CharInSet(T[Q], ['0'..'9', '.', '-', '+']) do Inc(Q);
  if Q = P then Exit;
  Val(Copy(T, P, Q - P), V, Code);
  P := Q;
  Result := Code = 0;
end;

function PDFNumberAfter(const T, Key: string; out V: Double): Boolean;
var
  P: Integer;
begin
  P := PDFValuePos(T, Key);
  Result := (P > 0) and PDFNumberAt(T, P, V);
end;

{ "N G R" at P: the object number. }
function PDFRefAt(const T: string; P: Integer; out ObjID: Integer): Boolean;
var
  N, G: Double;
begin
  Result := False;
  if not PDFNumberAt(T, P, N) then Exit;
  if not PDFNumberAt(T, P, G) then Exit;
  while (P <= Length(T)) and IsPDFWS(T[P]) do Inc(P);
  if (P > Length(T)) or (T[P] <> 'R') then Exit;
  ObjID := Trunc(N);
  Result := True;
end;

{ The inside of the array that starts at the first '[' from P (nested
  arrays kept whole). }
function PDFArrayFrom(const T: string; P: Integer; out Inner: string): Boolean;
var
  Depth, Q: Integer;
begin
  Result := False;
  while (P <= Length(T)) and (T[P] <> '[') do Inc(P);
  if P > Length(T) then Exit;
  Depth := 0;
  Q := P;
  while Q <= Length(T) do
  begin
    if T[Q] = '[' then Inc(Depth)
    else if T[Q] = ']' then
    begin
      Dec(Depth);
      if Depth = 0 then
      begin
        Inner := Copy(T, P + 1, Q - P - 1);
        Exit(True);
      end;
    end;
    Inc(Q);
  end;
end;

{ The array that is Key's value in T, written there or held by another
  object ("/Widths 467 0 R"). }
function PDFArrayValue(const S, T, Key: string;
  const ObjIndex: TDictionary<Integer, Integer>; out Inner: string): Boolean;
var
  P, Ref: Integer;
begin
  Result := False;
  P := PDFValuePos(T, Key);
  if P = 0 then Exit;
  if (P <= Length(T)) and (T[P] = '[') then
    Exit(PDFArrayFrom(T, P, Inner));
  if PDFRefAt(T, P, Ref) then
    Result := PDFArrayFrom(PDFObjectText(S, ObjIndex, Ref), 1, Inner);
end;

{ Split a string on any of the given delimiter characters. Portable replacement
  for the Delphi-only TStringHelper.Split (not available under FPC). }
function SplitChars(const S: string; const Delims: array of Char): TArray<string>;
var
  I, Start: Integer;
  D: Char;
  IsDelim: Boolean;
begin
  SetLength(Result, 0);
  Start := 1;
  for I := 1 to Length(S) do
  begin
    IsDelim := False;
    for D in Delims do
      if S[I] = D then
      begin
        IsDelim := True;
        Break;
      end;
    if IsDelim then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Copy(S, Start, I - Start);
      Start := I + 1;
    end;
  end;
  SetLength(Result, Length(Result) + 1);
  Result[High(Result)] := Copy(S, Start, Length(S) - Start + 1);
end;

{ Join lines with the platform line break. Uses a TList<string> (which stores
  real UnicodeStrings under both Delphi and FPC) rather than TStringList/
  TStringBuilder, whose FPC implementations are AnsiString-backed and would
  lose code points above U+00FF. }
function JoinLines(const Lines: TList<string>): string;
var
  I, Total, P, BreakLen: Integer;
  L, Brk: string;
begin
  Result := '';
  Brk := sLineBreak;
  BreakLen := Length(Brk);
  Total := 0;
  for I := 0 to Lines.Count - 1 do
    Inc(Total, Length(Lines[I]) + BreakLen);
  if Total = 0 then Exit;

  SetLength(Result, Total);
  P := 1;
  for I := 0 to Lines.Count - 1 do
  begin
    L := Lines[I];
    if Length(L) > 0 then
    begin
      Move(L[1], Result[P], Length(L) * SizeOf(Char));
      Inc(P, Length(L));
    end;
    if BreakLen > 0 then
    begin
      Move(Brk[1], Result[P], BreakLen * SizeOf(Char));
      Inc(P, BreakLen);
    end;
  end;
  { Drop the trailing line break. }
  SetLength(Result, (P - 1) - BreakLen);
end;

{ Convert a UTF-16BE hex destination (as found in /ToUnicode bf entries) into a
  Delphi/FPC UnicodeString. Every 4 hex digits become one UTF-16 code unit. }
function HexUTF16ToStr(const Hex: string): string;
var
  I, Len: Integer;
begin
  Result := '';
  Len := Length(Hex);
  I := 1;
  while I + 3 <= Len do
  begin
    Result := Result + Char(StrToIntDef('$' + Copy(Hex, I, 4), 0));
    Inc(I, 4);
  end;
  if I + 1 <= Len then
    Result := Result + Char(StrToIntDef('$' + Copy(Hex, I, 2), 0));
end;

class function TPDFParser.HexToRawBytes(const HexStr: string): string;
var
  H1: string;
  I, Len: Integer;
begin
  Result := '';
  H1 := HexStr;
  if (Length(H1) mod 2) <> 0 then
    H1 := H1 + '0';
  Len := Length(H1);
  I := 1;
  while I + 1 <= Len do
  begin
    Result := Result + Char(StrToIntDef('$' + Copy(H1, I, 2), 0));
    Inc(I, 2);
  end;
end;

class function TPDFParser.ParseToUnicodeCMap(const CMapStr: string): TDictionary<Integer, string>;
var
  Len: Integer;

  function IsWS(C: Char): Boolean;
  begin
    Result := CharInSet(C, [#9, #10, #12, #13, #32]);
  end;

  function NextHex(var P: Integer; Bound: Integer; out Hex: string): Boolean;
  begin
    Hex := '';
    Result := False;
    while (P <= Bound) and (CMapStr[P] <> '<') and (CMapStr[P] <> '[') and (CMapStr[P] <> ']') do
      Inc(P);
    if (P > Bound) or (CMapStr[P] <> '<') then Exit;
    Inc(P);
    while (P <= Bound) and (CMapStr[P] <> '>') do
    begin
      if not IsWS(CMapStr[P]) then
        Hex := Hex + CMapStr[P];
      Inc(P);
    end;
    Inc(P);
    Result := True;
  end;

var
  P, BlockStart, BlockEnd: Integer;
  SrcHex, DstHex, LoHex, HiHex: string;
  Code, Lo, Hi, BaseVal, C: Integer;
begin
  Result := TDictionary<Integer, string>.Create;
  Len := Length(CMapStr);

  P := 1;
  repeat
    BlockStart := Pos('beginbfchar', CMapStr, P);
    if BlockStart = 0 then Break;
    BlockStart := BlockStart + Length('beginbfchar');
    BlockEnd := Pos('endbfchar', CMapStr, BlockStart);
    if BlockEnd = 0 then BlockEnd := Len + 1;
    P := BlockStart;
    while P < BlockEnd do
    begin
      if not NextHex(P, BlockEnd, SrcHex) then Break;
      if not NextHex(P, BlockEnd, DstHex) then Break;
      Code := StrToIntDef('$' + SrcHex, -1);
      if Code >= 0 then
        Result.AddOrSetValue(Code, HexUTF16ToStr(DstHex));
    end;
    P := BlockEnd + Length('endbfchar');
  until False;

  P := 1;
  repeat
    BlockStart := Pos('beginbfrange', CMapStr, P);
    if BlockStart = 0 then Break;
    BlockStart := BlockStart + Length('beginbfrange');
    BlockEnd := Pos('endbfrange', CMapStr, BlockStart);
    if BlockEnd = 0 then BlockEnd := Len + 1;
    P := BlockStart;
    while P < BlockEnd do
    begin
      if not NextHex(P, BlockEnd, LoHex) then Break;
      if not NextHex(P, BlockEnd, HiHex) then Break;
      Lo := StrToIntDef('$' + LoHex, -1);
      Hi := StrToIntDef('$' + HiHex, -1);
      if (Lo < 0) or (Hi < 0) then Break;
      while (P <= BlockEnd) and IsWS(CMapStr[P]) do Inc(P);
      if (P <= BlockEnd) and (CMapStr[P] = '[') then
      begin
        Inc(P);
        C := Lo;
        while (P <= BlockEnd) and (CMapStr[P] <> ']') do
        begin
          while (P <= BlockEnd) and IsWS(CMapStr[P]) do Inc(P);
          if (P <= BlockEnd) and (CMapStr[P] = ']') then Break;
          if not NextHex(P, BlockEnd, DstHex) then Break;
          if C <= Hi then
            Result.AddOrSetValue(C, HexUTF16ToStr(DstHex));
          Inc(C);
        end;
        if (P <= BlockEnd) and (CMapStr[P] = ']') then Inc(P);
      end
      else
      begin
        if not NextHex(P, BlockEnd, DstHex) then Break;
        BaseVal := StrToIntDef('$' + DstHex, 0);
        for C := Lo to Hi do
        begin
          if Length(DstHex) <= 4 then
            Result.AddOrSetValue(C, Char(Word(BaseVal + (C - Lo))))
          else
            Result.AddOrSetValue(C, HexUTF16ToStr(DstHex));
        end;
      end;
    end;
    P := BlockEnd + Length('endbfrange');
  until False;
end;

class function TPDFParser.BuildObjectIndex(const S: string): TDictionary<Integer, Integer>;
var
  ObjPos, Q, IdEnd, GenEnd, ObjID, Len: Integer;

  function IsWS(C: Char): Boolean;
  begin
    Result := CharInSet(C, [#9, #10, #12, #13, #32]);
  end;

begin
  Result := TDictionary<Integer, Integer>.Create;
  Len := Length(S);
  ObjPos := 1;
  repeat
    ObjPos := Pos('obj', S, ObjPos);
    if ObjPos = 0 then Break;
    Q := ObjPos - 1;
    if (Q >= 1) and IsWS(S[Q]) then
    begin
      while (Q >= 1) and IsWS(S[Q]) do Dec(Q);
      GenEnd := Q;
      while (Q >= 1) and CharInSet(S[Q], ['0'..'9']) do Dec(Q);
      if Q < GenEnd then
      begin
        while (Q >= 1) and IsWS(S[Q]) do Dec(Q);
        IdEnd := Q;
        while (Q >= 1) and CharInSet(S[Q], ['0'..'9']) do Dec(Q);
        if Q < IdEnd then
        begin
          ObjID := StrToIntDef(Copy(S, Q + 1, IdEnd - Q), -1);
          if ObjID >= 0 then
            Result.AddOrSetValue(ObjID, Q + 1);
        end;
      end;
    end;
    ObjPos := ObjPos + 3;
  until False;
end;

class function TPDFParser.GetObjectStreamData(const S: string; const Bytes: TBytes;
  const ObjIndex: TDictionary<Integer, Integer>; ObjID: Integer): TBytes;
var
  StartPos, StreamIdx, EndStreamIdx, EndObjIdx, DataStart, DataLen: Integer;
  Dict: string;
  Raw: TBytes;
begin
  SetLength(Result, 0);
  if not ObjIndex.TryGetValue(ObjID, StartPos) then Exit;

  StreamIdx := Pos('stream', S, StartPos);
  if StreamIdx = 0 then Exit;
  EndObjIdx := Pos('endobj', S, StartPos);
  if (EndObjIdx > 0) and (StreamIdx > EndObjIdx) then Exit;

  EndStreamIdx := Pos('endstream', S, StreamIdx + 6);
  if EndStreamIdx = 0 then Exit;

  DataStart := StreamIdx + 6;
  while (DataStart < EndStreamIdx) and CharInSet(S[DataStart], [#10, #13]) do
    Inc(DataStart);

  DataLen := EndStreamIdx - DataStart;
  if DataLen <= 0 then Exit;

  SetLength(Raw, DataLen);
  Move(Bytes[DataStart - 1], Raw[0], DataLen);

  Dict := Copy(S, StartPos, StreamIdx - StartPos);
  if ContainsText(Dict, '/FlateDecode') or ContainsText(Dict, '/Fl') then
    Result := DecompressFlate(Raw)
  else
    Result := Raw;
end;

class procedure TPDFParser.BuildFonts(const S: string; const Bytes: TBytes;
  const ObjIndex: TDictionary<Integer, Integer>;
  const Fonts: TObjectDictionary<Integer, TFontInfo>);
var
  Pair: TPair<Integer, Integer>;
  Head: string;
  TUPos, P, Len: Integer;
  NumStr: string;
  TUId: Integer;
  CMapBytes: TBytes;
  FI: TFontInfo;
  EndObj: Integer;
begin
  for Pair in ObjIndex do
  begin
    (* This object's own dictionary only: up to its endobj, at most 800
       characters. The 800 alone ran on into the objects after it, so a
       simple WinAnsi font (Word's /F1, body text) followed closely by a
       Type0 font with a /ToUnicode took that font's two-byte map, and its
       one-byte strings decoded to nothing: a Word staff report kept a
       third of its text, every plain body line gone. *)
    EndObj := Pos('endobj', S, Pair.Value);
    if (EndObj > 0) and (EndObj - Pair.Value < 800) then
      Head := Copy(S, Pair.Value, EndObj - Pair.Value)
    else
      Head := Copy(S, Pair.Value, 800);
    TUPos := Pos('/ToUnicode', Head);
    if TUPos = 0 then Continue;

    P := TUPos + Length('/ToUnicode');
    Len := Length(Head);
    while (P <= Len) and CharInSet(Head[P], [#9, #10, #12, #13, #32]) do Inc(P);
    NumStr := '';
    while (P <= Len) and CharInSet(Head[P], ['0'..'9']) do
    begin
      NumStr := NumStr + Head[P];
      Inc(P);
    end;
    TUId := StrToIntDef(NumStr, -1);
    if TUId < 0 then Continue;

    CMapBytes := GetObjectStreamData(S, Bytes, ObjIndex, TUId);
    if Length(CMapBytes) = 0 then Continue;

    FI := TFontInfo.Create;
    FI.TwoByte := ContainsText(Head, '/Type0');
    FI.ToUni := ParseToUnicodeCMap(BytesToString(CMapBytes));
    Fonts.AddOrSetValue(Pair.Key, FI);
  end;
end;

{ Build a document-wide map of font resource name (e.g. "F30") -> font
  object id, restricted to fonts that actually carry a /ToUnicode CMap.

  Known limitation: PDF font resource names are scoped to a page's
  resource dictionary, not the document. Two pages can both define /F1
  pointing at different subset fonts (common in LaTeX output where each
  page gets its own subset). Because this map is document-wide and
  AddOrSetValue is last-write-wins, pages using the *other* /F1 will
  decode with the wrong /ToUnicode map and produce garbled glyphs for
  those runs. Fixing this requires per-page resource maps threaded
  through ParseTextOperators; deferred -- single-font and
  same-font-across-pages documents (the majority of technical PDFs)
  work correctly, and the CP1252 fallback in DecodeStringBytes still
  yields readable plain ASCII even when the /ToUnicode lookup misses. }
class function TPDFParser.BuildResourceFontMap(const S: string;
  const Fonts: TObjectDictionary<Integer, TFontInfo>): TDictionary<string, Integer>;
var
  M: TMatch;
  Name: string;
  ObjID: Integer;
begin
  Result := TDictionary<string, Integer>.Create;
  M := TRegEx.Match(S, '/([A-Za-z][A-Za-z0-9]*)\s+(\d+)\s+\d+\s+R\b');
  while M.Success do
  begin
    ObjID := StrToIntDef(M.Groups[2].Value, -1);
    if (ObjID >= 0) and Fonts.ContainsKey(ObjID) then
    begin
      Name := M.Groups[1].Value;
      Result.AddOrSetValue(Name, ObjID);
    end;
    M := M.NextMatch;
  end;
end;

(* Glyph widths for every font object that has them, keyed by object id.
   A Type0 font's come from its descendant CIDFont (/W, /DW). *)
class procedure TPDFParser.BuildFontWidths(const S: string;
  const ObjIndex: TDictionary<Integer, Integer>;
  const WidthFonts: TObjectDictionary<Integer, TFontWidths>);
var
  Pair: TPair<Integer, Integer>;
  T, D, A: string;
  P, Ref, K, C1, C2, Code: Integer;
  FW: TFontWidths;
  V, Sum: Double;
  Nums: TList<Double>;
  N: Integer;
begin
  Nums := TList<Double>.Create;
  try
    for Pair in ObjIndex do
    begin
      T := Copy(S, Pair.Value, 400);
      if Pos('/Font', T) = 0 then Continue;
      T := PDFObjectText(S, ObjIndex, Pair.Key);
      if Pos('stream', T) > 0 then Continue;
      if (PDFValuePos(T, '/Widths') = 0) and (Pos('/Type0', T) = 0) then Continue;

      FW := TFontWidths.Create;
      try
        if Pos('/Type0', T) > 0 then
        begin
          FW.CID := True;
          { /DescendantFonts [11 0 R], or 10 0 R holding [11 0 R] }
          if not PDFArrayValue(S, T, '/DescendantFonts', ObjIndex, A) then A := '';
          if (A <> '') and PDFRefAt(A, 1, Ref) then
          begin
            D := PDFObjectText(S, ObjIndex, Ref);
            if PDFNumberAfter(D, '/DW', V) then FW.DW := V;
            if PDFArrayValue(S, D, '/W', ObjIndex, A) then
            begin
              { c [w1 w2 ...]  or  c1 c2 w }
              FW.CIDW := TDictionary<Integer, Double>.Create;
              Nums.Clear;
              P := 1;
              while P <= Length(A) do
              begin
                while (P <= Length(A)) and IsPDFWS(A[P]) do Inc(P);
                if P > Length(A) then Break;
                if A[P] = '[' then
                begin
                  if PDFArrayFrom(A, P, D) and (Nums.Count >= 1) then
                  begin
                    C1 := Trunc(Nums[Nums.Count - 1]);
                    K := 1;
                    N := 0;
                    while PDFNumberAt(D, K, V) do
                    begin
                      FW.CIDW.AddOrSetValue(C1 + N, V);
                      Inc(N);
                    end;
                  end;
                  Nums.Clear;
                  while (P <= Length(A)) and (A[P] <> ']') do Inc(P);
                  Inc(P);
                end
                else if PDFNumberAt(A, P, V) then
                begin
                  Nums.Add(V);
                  if Nums.Count = 3 then
                  begin
                    C1 := Trunc(Nums[0]);
                    C2 := Trunc(Nums[1]);
                    if (C2 >= C1) and (C2 - C1 < 65536) then
                      for Code := C1 to C2 do
                        FW.CIDW.AddOrSetValue(Code, Nums[2]);
                    Nums.Clear;
                  end;
                end
                else
                  Inc(P);
              end;
            end;
          end;
        end
        else
        begin
          if PDFNumberAfter(T, '/FirstChar', V) then FW.FirstChar := Trunc(V);
          if PDFArrayValue(S, T, '/Widths', ObjIndex, A) then
          begin
            Nums.Clear;
            P := 1;
            while PDFNumberAt(A, P, V) do Nums.Add(V);
            SetLength(FW.Widths, Nums.Count);
            Sum := 0;
            N := 0;
            for K := 0 to Nums.Count - 1 do
            begin
              FW.Widths[K] := Nums[K];
              if Nums[K] > 0 then
              begin
                Sum := Sum + Nums[K];
                Inc(N);
              end;
            end;
            { A code outside the table: the font's average, not 0 }
            if N > 0 then FW.Missing := Sum / N;
          end;
        end;
        WidthFonts.AddOrSetValue(Pair.Key, FW);
        FW := nil;
      finally
        FW.Free;
      end;
    end;
  finally
    Nums.Free;
  end;
end;

{ Font resource name -> font object id, for the fonts BuildFontWidths knows
  (the same document-wide map, and limitation, as BuildResourceFontMap). }
class function TPDFParser.BuildWidthNameMap(const S: string;
  const WidthFonts: TObjectDictionary<Integer, TFontWidths>): TDictionary<string, Integer>;
var
  M: TMatch;
  ObjID: Integer;
begin
  Result := TDictionary<string, Integer>.Create;
  M := TRegEx.Match(S, '/([A-Za-z][A-Za-z0-9]*)\s+(\d+)\s+\d+\s+R\b');
  while M.Success do
  begin
    ObjID := StrToIntDef(M.Groups[2].Value, -1);
    if (ObjID >= 0) and WidthFonts.ContainsKey(ObjID) then
      Result.AddOrSetValue(M.Groups[1].Value, ObjID);
    M := M.NextMatch;
  end;
end;

class function TPDFParser.DecodeStringBytes(const Raw: string; Font: TFontInfo): string;
var
  K, Len, Code: Integer;
  U: string;
begin
  Result := '';
  Len := Length(Raw);
  if (Font <> nil) and Assigned(Font.ToUni) and Font.TwoByte then
  begin
    K := 1;
    while K + 1 <= Len do
    begin
      Code := (Ord(Raw[K]) shl 8) or Ord(Raw[K + 1]);
      if Font.ToUni.TryGetValue(Code, U) then
      begin
        if U <> #$FFFF then
          Result := Result + U;
      end;
      Inc(K, 2);
    end;
  end
  else if (Font <> nil) and Assigned(Font.ToUni) then
  begin
    for K := 1 to Len do
    begin
      Code := Ord(Raw[K]);
      if Font.ToUni.TryGetValue(Code, U) then
      begin
        if U <> #$FFFF then
          Result := Result + U;
      end
      else
        Result := Result + CP1252ByteToChar(Code);
    end;
  end
  else
  begin
    for K := 1 to Len do
      Result := Result + CP1252ByteToChar(Ord(Raw[K]));
  end;
end;

class function TPDFParser.CP1252ByteToChar(B: Byte): Char;
begin
  case B of
    $80: Result := #$20AC;
    $82: Result := #$201A;
    $83: Result := #$0192;
    $84: Result := #$201E;
    $85: Result := #$2026;
    $86: Result := #$2020;
    $87: Result := #$2021;
    $88: Result := #$02C6;
    $89: Result := #$2030;
    $8A: Result := #$0160;
    $8B: Result := #$2039;
    $8C: Result := #$0152;
    $8E: Result := #$017D;
    $91: Result := #$2018;
    $92: Result := #$2019;
    $93: Result := #$201C;
    $94: Result := #$201D;
    $95: Result := #$2022;
    $96: Result := #$2013;
    $97: Result := #$2014;
    $98: Result := #$02DC;
    $99: Result := #$2122;
    $9A: Result := #$0161;
    $9B: Result := #$203A;
    $9C: Result := #$0153;
    $9E: Result := #$017E;
    $9F: Result := #$0178;
  else
    Result := Char(B);
  end;
end;

class function TPDFParser.DecodePDFString(const S: string): string;
var
  I, Len: Integer;
  OctVal, OctCount: Integer;
begin
  Result := '';
  I := 1;
  Len := Length(S);
  while I <= Len do
  begin
    if (S[I] = '\') and (I < Len) then
    begin
      Inc(I);
      if CharInSet(S[I], ['0'..'7']) then
      begin
        OctVal := 0;
        OctCount := 0;
        while (I <= Len) and CharInSet(S[I], ['0'..'7']) and (OctCount < 3) do
        begin
          OctVal := OctVal * 8 + (Ord(S[I]) - Ord('0'));
          Inc(OctCount);
          Inc(I);
        end;
        Dec(I);
        Result := Result + CP1252ByteToChar(OctVal);
      end
      else
      begin
        case S[I] of
          'n': Result := Result + #10;
          'r': Result := Result + #13;
          't': Result := Result + #9;
          'b': Result := Result + #8;
          'f': Result := Result + #12;
          '(', ')', '\': Result := Result + S[I];
          #13:
            begin
              if (I < Len) and (S[I + 1] = #10) then
                Inc(I);
            end;
          #10: ;
        else
          Result := Result + S[I];
        end;
      end;
    end
    else
    begin
      Result := Result + S[I];
    end;
    Inc(I);
  end;
end;

class function TPDFParser.BytesToString(const Bytes: TBytes): string;
var
  I: Integer;
begin
  SetLength(Result, Length(Bytes));
  for I := 0 to Length(Bytes) - 1 do
    Result[I + 1] := Char(Bytes[I]);
end;

class function TPDFParser.DecompressFlate(const InputBytes: TBytes): TBytes;
begin
  { Raw zlib/FlateDecode inflate, provided portably by PasClaw.KB.PDF.Compat
    (System.ZLib under Delphi, paszlib/zstream under FPC). }
  Result := InflateBytes(InputBytes);
end;

class function TPDFParser.GetPrecedingDictionary(const S: string; StreamIdx: Integer): string;
var
  P: Integer;
  NestCount: Integer;
begin
  Result := '';
  P := StreamIdx - 1;
  while (P > 0) and (S[P] <= ' ') do
    Dec(P);

  if (P > 1) and (S[P] = '>') and (S[P - 1] = '>') then
  begin
    NestCount := 1;
    Dec(P, 2);
    while (P > 1) and (NestCount > 0) do
    begin
      if (S[P] = '>') and (S[P - 1] = '>') then
      begin
        Inc(NestCount);
        Dec(P, 2);
      end
      else if (S[P] = '<') and (S[P - 1] = '<') then
      begin
        Dec(NestCount);
        if NestCount = 0 then
        begin
          Result := Copy(S, P - 1, (StreamIdx - 1) - (P - 1) + 1);
          Exit;
        end;
        Dec(P, 2);
      end
      else
        Dec(P);
    end;
  end;
end;

class function TPDFParser.DecodeHexPDFString(const HexStr: string): string;
var
  Len: Integer;
  I: Integer;
  H1: string;
  C: Word;
  IsUnicode: Boolean;
begin
  Result := '';
  Len := Length(HexStr);
  if Len = 0 then Exit;

  H1 := HexStr;
  if (Len mod 2) <> 0 then
    H1 := H1 + '0';

  Len := Length(H1);

  IsUnicode := False;
  if (Len >= 4) and ((Len mod 4) = 0) then
  begin
    C := StrToIntDef('$' + Copy(H1, 1, 2), 0);
    if (C = $FE) or (C = $FF) or (C = $00) then
      IsUnicode := True;
  end;

  if IsUnicode then
  begin
    I := 1;
    if (Len >= 8) and (Copy(H1, 1, 4) = 'FEFF') then
      Inc(I, 4)
    else if (Len >= 8) and (Copy(H1, 1, 4) = 'feff') then
      Inc(I, 4);

    while I <= Len - 3 do
    begin
      C := StrToIntDef('$' + Copy(H1, I, 4), 0);
      if C <> 0 then
        Result := Result + Char(C);
      Inc(I, 4);
    end;
  end
  else
  begin
    I := 1;
    while I <= Len - 1 do
    begin
      C := StrToIntDef('$' + Copy(H1, I, 2), 0);
      if C <> 0 then
        Result := Result + Char(C);
      Inc(I, 2);
    end;
  end;
end;

class function TPDFParser.ParseTextOperators(const BlockS: string;
  const ResFontMap: TDictionary<string, Integer>;
  const Fonts: TObjectDictionary<Integer, TFontInfo>;
  const WidthMap: TDictionary<string, Integer>;
  const WidthFonts: TObjectDictionary<Integer, TFontWidths>;
  out Geo: TTextGeo): string;
var
  I, J, Len: Integer;
  InParen: Boolean;
  ParenDepth: Integer;
  InHex: Boolean;
  InsideTJ: Boolean;
  CurrentStr: string;
  CurrentHex: string;
  NumStr: string;
  OctVal, OctCount: Integer;
  CurFont: TFontInfo;
  CurW: TFontWidths;
  LastName: string;
  FID: Integer;
  { Set when a positioning operator (Td/TD/Tm/T*/'/") follows an
    already-emitted string; the next text-show operator prepends a
    space before its decoded bytes. Without this, a BT block of the
    form `(Hello) Tj 50 0 Td (World) Tj` extracts as "HelloWorld"
    instead of "Hello World" -- TJ-array negative-number spacing
    already handled below covers only positioned glyphs inside a
    single TJ operand. }
  NeedSpaceBeforeNext: Boolean;
  { The text state, as much of it as says where shown text sits on its
    line: the operands of the operator being read, the font size, the
    text matrix's scale (a, d) and origin, the line start and leading. }
  Ops: array[0..5] of Double;
  NOps: Integer;
  OpWord: string;
  Num: Double;
  ValCode: Integer;
  FontSize, TA, TDy, TX, TY, LX, LY, TL: Double;
  Placed: Boolean;

  procedure PushOp(V: Double);
  var
    K: Integer;
  begin
    if NOps = Length(Ops) then
    begin
      for K := 0 to High(Ops) - 1 do
        Ops[K] := Ops[K + 1];
      Dec(NOps);
    end;
    Ops[NOps] := V;
    Inc(NOps);
  end;

  { The operand FromEnd places from the last (1 = the last one). }
  function Op(FromEnd: Integer): Double;
  begin
    if FromEnd <= NOps then
      Result := Ops[NOps - FromEnd]
    else
      Result := 0;
  end;

  procedure MoveLine(DX, DY: Double);
  begin
    LX := LX + DX * TA;
    LY := LY + DY * TDy;
    TX := LX;
    TY := LY;
  end;

  procedure EmitWithSpacing(const Decoded: string);
  begin
    if NeedSpaceBeforeNext then
    begin
      if (Result <> '') and (Result[Length(Result)] <> ' ') then
        Result := Result + ' ';
      NeedSpaceBeforeNext := False;
    end;
    Result := Result + Decoded;
  end;

  { A string shown: its text, and how far it moves the pen -- from the
    font's widths, or half the size a character without them. }
  procedure Show(const Raw: string);
  var
    Decoded: string;
    Adv: Double;
  begin
    Decoded := DecodeStringBytes(Raw, CurFont);
    if Placed and (Decoded <> '') and (not Geo.Valid) then
    begin
      Geo.Valid := True;
      Geo.StartX := TX;
      Geo.StartY := TY;
    end;
    EmitWithSpacing(Decoded);
    if CurW <> nil then
      Adv := CurW.Advance(Raw)
    else
      Adv := 500 * Length(Decoded);
    TX := TX + Adv / 1000 * FontSize * TA;
    if Geo.Valid then
    begin
      Geo.EndX := TX;
      Geo.EndY := TY;
      Geo.Size := Abs(FontSize * TA);
    end;
  end;

begin
  Result := '';
  I := 1;
  Len := Length(BlockS);
  InParen := False;
  ParenDepth := 0;
  InHex := False;
  CurrentStr := '';
  CurrentHex := '';
  InsideTJ := False;
  CurFont := nil;
  CurW := nil;
  LastName := '';
  NeedSpaceBeforeNext := False;
  NOps := 0;
  FontSize := 0;
  TA := 1;
  TDy := 1;
  TX := 0;
  TY := 0;
  LX := 0;
  LY := 0;
  TL := 0;
  Placed := False;
  Geo.Valid := False;
  Geo.StartX := 0;
  Geo.StartY := 0;
  Geo.EndX := 0;
  Geo.EndY := 0;
  Geo.Size := 0;

  while I <= Len do
  begin
    if InParen then
    begin
      if (BlockS[I] = '\') and (I < Len) then
      begin
        Inc(I);
        if CharInSet(BlockS[I], ['0'..'7']) then
        begin
          OctVal := 0;
          OctCount := 0;
          while (I <= Len) and CharInSet(BlockS[I], ['0'..'7']) and (OctCount < 3) do
          begin
            OctVal := OctVal * 8 + (Ord(BlockS[I]) - Ord('0'));
            Inc(OctCount);
            Inc(I);
          end;
          Dec(I);
          CurrentStr := CurrentStr + Char(OctVal and $FF);
        end
        else
        begin
          case BlockS[I] of
            'n': CurrentStr := CurrentStr + #10;
            'r': CurrentStr := CurrentStr + #13;
            't': CurrentStr := CurrentStr + #9;
            'b': CurrentStr := CurrentStr + #8;
            'f': CurrentStr := CurrentStr + #12;
            '(', ')', '\': CurrentStr := CurrentStr + BlockS[I];
            #13:
              begin
                if (I < Len) and (BlockS[I + 1] = #10) then
                  Inc(I);
              end;
            #10: ;
          else
            CurrentStr := CurrentStr + BlockS[I];
          end;
        end;
      end
      else if BlockS[I] = '(' then
      begin
        Inc(ParenDepth);
        CurrentStr := CurrentStr + '(';
      end
      else if BlockS[I] = ')' then
      begin
        Dec(ParenDepth);
        if ParenDepth = 0 then
        begin
          InParen := False;
          Show(CurrentStr);
          CurrentStr := '';
        end
        else
          CurrentStr := CurrentStr + ')';
      end
      else
      begin
        CurrentStr := CurrentStr + BlockS[I];
      end;
    end
    else if InHex then
    begin
      if BlockS[I] = '>' then
      begin
        InHex := False;
        Show(HexToRawBytes(CurrentHex));
        CurrentHex := '';
      end
      else if CharInSet(BlockS[I], ['0'..'9', 'a'..'f', 'A'..'F']) then
      begin
        CurrentHex := CurrentHex + BlockS[I];
      end;
    end
    else
    begin
      if BlockS[I] = '(' then
      begin
        InParen := True;
        ParenDepth := 1;
        CurrentStr := '';
      end
      else if BlockS[I] = '<' then
      begin
        if (I < Len) and (BlockS[I + 1] = '<') then
        begin
          Inc(I);
        end
        else
        begin
          InHex := True;
          CurrentHex := '';
        end;
      end
      else if BlockS[I] = '/' then
      begin
        J := I + 1;
        LastName := '';
        while (J <= Len) and CharInSet(BlockS[J], ['A'..'Z', 'a'..'z', '0'..'9']) do
        begin
          LastName := LastName + BlockS[J];
          Inc(J);
        end;
        I := J - 1;
      end
      else if BlockS[I] = '[' then
      begin
        InsideTJ := True;
      end
      else if BlockS[I] = ']' then
      begin
        InsideTJ := False;
      end
      else if CharInSet(BlockS[I], ['0'..'9', '.', '-', '+']) then
      begin
        J := I;
        while (J <= Len) and CharInSet(BlockS[J], ['0'..'9', '.', '-', '+']) do
          Inc(J);
        NumStr := Copy(BlockS, I, J - I);
        I := J - 1;
        Val(NumStr, Num, ValCode);
        if ValCode = 0 then
        begin
          if InsideTJ then
          begin
            { A TJ adjustment: thousandths of the size, moving the pen
              left. A large negative one is a word gap. }
            TX := TX - Num / 1000 * FontSize * TA;
            if Trunc(-Num) > 120 then
              Result := Result + ' ';
          end
          else
            PushOp(Num);
        end;
      end
      else if (BlockS[I] = '''') or (BlockS[I] = '"') then
      begin
        { ' (move to next line + show string) and " (move + show + adjust
          spacings) are text-show ops preceded by an implicit line break,
          so always treat as a word boundary. }
        if Result <> '' then
          NeedSpaceBeforeNext := True;
        MoveLine(0, -TL);
        NOps := 0;
      end
      else if CharInSet(BlockS[I], ['A'..'Z', 'a'..'z', '*']) then
      begin
        J := I;
        while (J <= Len) and CharInSet(BlockS[J], ['A'..'Z', 'a'..'z', '*']) do
          Inc(J);
        OpWord := Copy(BlockS, I, J - I);
        I := J - 1;
        if OpWord = 'Tf' then
        begin
          CurFont := nil;
          if (ResFontMap <> nil) and ResFontMap.TryGetValue(LastName, FID) then
            Fonts.TryGetValue(FID, CurFont);
          CurW := nil;
          if (WidthMap <> nil) and WidthMap.TryGetValue(LastName, FID) then
            WidthFonts.TryGetValue(FID, CurW);
          if NOps >= 1 then
            FontSize := Op(1);
        end
        else if (OpWord = 'Td') or (OpWord = 'TD') or (OpWord = 'Tm') or
                (OpWord = 'T*') then
        begin
          { Td (translate), TD (translate + set leading), Tm (set matrix),
            T* (next line): all position operators between text shows.
            Mark that we need a space before the next emission so word-
            per-Tj layouts ("BT (Hello) Tj 50 0 Td (World) Tj ET") don't
            run together. }
          if Result <> '' then
            NeedSpaceBeforeNext := True;
          if OpWord = 'Tm' then
          begin
            if NOps >= 6 then
            begin
              TA := Op(6);
              TDy := Op(3);
              LX := Op(2);
              LY := Op(1);
              TX := LX;
              TY := LY;
              Placed := True;
            end;
          end
          else if OpWord = 'T*' then
            MoveLine(0, -TL)
          else
          begin
            if OpWord = 'TD' then
              TL := -Op(1);
            MoveLine(Op(2), Op(1));
          end;
        end
        else if OpWord = 'TL' then
          TL := Op(1);
        NOps := 0;
      end;
    end;
    Inc(I);
  end;
end;

{ Collapse runs of whitespace to single spaces and drop blank lines.
  Implemented without regular expressions so it is safe on fully-decoded
  Unicode text (FPC's regexpr operates on a byte codepage and would mangle
  code points above U+00FF). }
class function TPDFParser.CollapseWhitespace(const Line: string): string;
var
  I, Len: Integer;
  PrevSpace: Boolean;
begin
  Result := '';
  Len := Length(Line);
  PrevSpace := False;
  for I := 1 to Len do
  begin
    if CharInSet(Line[I], [#9, #10, #11, #12, #13, #32]) then
    begin
      if not PrevSpace then
      begin
        Result := Result + ' ';
        PrevSpace := True;
      end;
    end
    else
    begin
      Result := Result + Line[I];
      PrevSpace := False;
    end;
  end;
  Result := Trim(Result);
end;

class function TPDFParser.CleanText(const S: string): string;
var
  Lines: TArray<string>;
  Line, CleanedLine: string;
  Cleaned: TList<string>;
begin
  Cleaned := TList<string>.Create;
  try
    Lines := SplitChars(S, [#13, #10]);
    for Line in Lines do
    begin
      CleanedLine := CollapseWhitespace(Line);
      if CleanedLine <> '' then
        Cleaned.Add(CleanedLine);
    end;
    Result := Trim(JoinLines(Cleaned));
  finally
    Cleaned.Free;
  end;
end;

class function TPDFParser.ExtractMetaValue(const S, Key: string): string;
var
  M: TMatch;
  Pattern: string;
begin
  Result := '';
  Pattern := Key + '\s*\(([^)]*)\)';
  M := TRegEx.Match(S, Pattern, [roIgnoreCase]);
  if M.Success then
  begin
    Result := Trim(DecodePDFString(M.Groups[1].Value));
    Exit;
  end;

  Pattern := Key + '\s*<([0-9a-fA-F]+)>';
  M := TRegEx.Match(S, Pattern, [roIgnoreCase]);
  if M.Success then
  begin
    Result := Trim(DecodeHexPDFString(M.Groups[1].Value));
    Exit;
  end;
end;

class function TPDFParser.ExtractPageCount(const S: string): Integer;
var
  M: TMatch;
begin
  Result := 0;
  M := TRegEx.Match(S, '/Type\s*/Page\b', [roIgnoreCase]);
  while M.Success do
  begin
    Inc(Result);
    M := M.NextMatch;
  end;

  if Result = 0 then
  begin
    M := TRegEx.Match(S, '/Count\s*(\d+)', [roIgnoreCase]);
    while M.Success do
    begin
      Result := StrToIntDef(M.Groups[1].Value, 0);
      if Result > 0 then
        Exit;
      M := M.NextMatch;
    end;
  end;
end;

class function TPDFParser.CountWords(const S: string): Integer;
var
  I, Len: Integer;
  InWord: Boolean;

  function IsWordChar(C: Char): Boolean;
  begin
    Result := CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '_']);
  end;

begin
  Result := 0;
  Len := Length(S);
  InWord := False;
  for I := 1 to Len do
  begin
    if IsWordChar(S[I]) then
    begin
      if not InWord then
      begin
        Inc(Result);
        InWord := True;
      end;
    end
    else
      InWord := False;
  end;
end;

class function TPDFParser.GetPageContentStreamIDs(const S: string; MaxPages: Integer; const PagesRange: string; out PageCounts: Integer): TList<Integer>;
var
  M: TMatch;
  P, DictStart, DictEnd: Integer;
  DictText, ContentsVal: string;
  MRef: TMatch;
begin
  Result := TList<Integer>.Create;
  PageCounts := 0;

  M := TRegEx.Match(S, '/Type\s*/Page\b', [roIgnoreCase]);
  while M.Success do
  begin
    Inc(PageCounts);
    if ((MaxPages <= 0) or (PageCounts <= MaxPages)) and IsPageInRange(PageCounts, PagesRange) then
    begin
      P := M.Index;
      DictStart := P;
      while (DictStart > 1) and not ((S[DictStart] = '<') and (S[DictStart - 1] = '<')) do
        Dec(DictStart);

      DictEnd := P;
      while (DictEnd < Length(S)) and not ((S[DictEnd] = '>') and (S[DictEnd + 1] = '>')) do
        Inc(DictEnd);

      if (DictStart > 1) and (DictEnd < Length(S)) then
      begin
        DictText := Copy(S, DictStart - 1, DictEnd - DictStart + 3);

        MRef := TRegEx.Match(DictText, '/Contents\s*([^/]+)', [roIgnoreCase]);
        if MRef.Success then
        begin
          ContentsVal := MRef.Groups[1].Value;
          MRef := TRegEx.Match(ContentsVal, '\b(\d+)\s+\d+\s+R\b', [roIgnoreCase]);
          while MRef.Success do
          begin
            Result.Add(StrToInt(MRef.Groups[1].Value));
            MRef := MRef.NextMatch;
          end;
        end;
      end;
    end;
    M := M.NextMatch;
  end;
end;

class function TPDFParser.IsPageInRange(const PageIdx: Integer; const RangeStr: string): Boolean;
var
  Tokens: TArray<string>;
  Token: string;
  TrimmedToken: string;
  DashPos: Integer;
  StartStr, EndStr: string;
  StartPage, EndPage, SpecificPage: Integer;
begin
  if Trim(RangeStr) = '' then
  begin
    Result := True;
    Exit;
  end;

  Result := False;
  Tokens := SplitChars(RangeStr, [',']);
  for Token in Tokens do
  begin
    TrimmedToken := Trim(Token);
    if TrimmedToken = '' then Continue;

    DashPos := Pos('-', TrimmedToken);
    if DashPos > 0 then
    begin
      StartStr := Trim(Copy(TrimmedToken, 1, DashPos - 1));
      EndStr := Trim(Copy(TrimmedToken, DashPos + 1, Length(TrimmedToken)));
      StartStr := Trim(Copy(Token, 1, DashPos - 1));
      EndStr := Trim(Copy(Token, DashPos + 1, Length(Token)));
      if TryStrToInt(StartStr, StartPage) and TryStrToInt(EndStr, EndPage) then
      begin
        if (PageIdx >= StartPage) and (PageIdx <= EndPage) then
        begin
          Result := True;
          Exit;
        end;
      end;
    end
    else
    begin
      if TryStrToInt(Token, SpecificPage) then
      begin
        if PageIdx = SpecificPage then
        begin
          Result := True;
          Exit;
        end;
      end;
    end;
  end;
end;

class function TPDFParser.IsValidPDFHeader(const FilePath: string): Boolean;
var
  FS: TFileStream;
  Buffer: array[0..3] of Byte;
begin
  Result := False;
  if not TFile.Exists(FilePath) then Exit;
  try
    FS := TFileStream.Create(FilePath, fmOpenRead or fmShareDenyNone);
    try
      if FS.Size >= 4 then
      begin
        FS.ReadBuffer(Buffer[0], 4);
        Result := (Buffer[0] = $25) and (Buffer[1] = $50) and (Buffer[2] = $44) and (Buffer[3] = $46);
      end;
    finally
      FS.Free;
    end;
  except
  end;
end;

{ True when T has the cm operator (a new coordinate system for what follows). }
function HasCmOperator(const T: string): Boolean;
var
  P: Integer;
begin
  Result := False;
  P := Pos('cm', T);
  while P > 0 do
  begin
    if ((P = 1) or IsPDFWS(T[P - 1])) and
       ((P + 2 > Length(T)) or IsPDFWS(T[P + 2])) then
      Exit(True);
    P := Pos('cm', T, P + 2);
  end;
end;

(* A block's text onto the lines: on the line before it when it carries on
   that line -- the same baseline, to the right of where the last block
   ended, no new coordinate system (cm) between them. Word writes each run
   of a line in its own BT block at an absolute position ("November 2", "4",
   ",", " 2026"), and each became a line of its own, so "November 24" was
   never in the text to find. A gap wider than a sixth of the size between
   them is a space; none is a run that carries on the same word. *)
procedure AddTextBlock(Lines: TList<string>; const BlockText: string;
  const Geo: TTextGeo; var Prev: TTextGeo; const Between: string);
var
  Sz, Gap: Double;
  Last: string;
begin
  if BlockText = '' then Exit;
  Sz := Prev.Size;
  if Geo.Size > Sz then Sz := Geo.Size;
  if Sz < 1 then Sz := 1;
  if Prev.Valid and Geo.Valid and (Lines.Count > 0) and
     (Abs(Geo.StartY - Prev.EndY) <= 0.3 * Sz) and
     (Geo.StartX >= Prev.EndX - 0.3 * Sz) and
     (not HasCmOperator(Between)) then
  begin
    Gap := Geo.StartX - Prev.EndX;
    Last := Lines[Lines.Count - 1];
    if (Gap > Sz / 6) and (Last <> '') and (Last[Length(Last)] <> ' ') and
       (BlockText[1] <> ' ') then
      Last := Last + ' ';
    Lines[Lines.Count - 1] := Last + BlockText;
  end
  else
    Lines.Add(BlockText);
  Prev := Geo;
end;

class function TPDFParser.ExtractTextAndMetadata(const FilePath: string; out Text: string; out Meta: TPDFMetadata; const MaxPages: Integer = 0; const PagesRange: string = ''): Boolean;
var
  Bytes, StreamBytes, Decompressed: TBytes;
  S, Dict, DecompressedStr, BlockText: string;
  StreamPos, StreamIdx, EndstreamIdx, DataStart, DataLen: Integer;
  TextBuilder: TList<string>;
  M: TMatch;
  ContentIDs: TList<Integer>;
  ObjID: Integer;
  ObjIdx, EndObjIdx: Integer;
  PagesProcessed: Integer;
  ParsedPageCount: Integer;
  ObjIndex: TDictionary<Integer, Integer>;
  Fonts: TObjectDictionary<Integer, TFontInfo>;
  ResFontMap: TDictionary<string, Integer>;
  WidthFonts: TObjectDictionary<Integer, TFontWidths>;
  WidthMap: TDictionary<string, Integer>;
  Geo, PrevGeo: TTextGeo;
  PrevEnd: Integer;
begin
  Result := False;
  Text := '';
  FillChar(Meta, SizeOf(Meta), 0);

  if not TFile.Exists(FilePath) then
    Exit;

  try
    Bytes := TFile.ReadAllBytes(FilePath);
    S := BytesToString(Bytes);

    Meta.Title := ExtractMetaValue(S, '/Title');
    Meta.Author := ExtractMetaValue(S, '/Author');
    Meta.Creator := ExtractMetaValue(S, '/Creator');
    Meta.Producer := ExtractMetaValue(S, '/Producer');
    Meta.PageCount := ExtractPageCount(S);

    ObjIndex := nil;
    Fonts := nil;
    ResFontMap := nil;
    WidthFonts := nil;
    WidthMap := nil;
    TextBuilder := TList<string>.Create;
    ContentIDs := nil;
    try
      ObjIndex := BuildObjectIndex(S);
      Fonts := TObjectDictionary<Integer, TFontInfo>.Create([doOwnsValues]);
      BuildFonts(S, Bytes, ObjIndex, Fonts);
      ResFontMap := BuildResourceFontMap(S, Fonts);
      WidthFonts := TObjectDictionary<Integer, TFontWidths>.Create([doOwnsValues]);
      BuildFontWidths(S, ObjIndex, WidthFonts);
      WidthMap := BuildWidthNameMap(S, WidthFonts);

      ContentIDs := GetPageContentStreamIDs(S, MaxPages, PagesRange, ParsedPageCount);

      if ContentIDs.Count > 0 then
      begin
        for ObjID in ContentIDs do
        begin
          { Use the precomputed object index so non-zero-generation
            content streams (e.g. "12 1 obj" after an incremental
            update) are still resolved. A regex hardcoded to "%d 0 obj"
            would miss them and the wrapper would mis-report a valid
            text PDF as "no extractable text". }
          if not ObjIndex.TryGetValue(ObjID, ObjIdx) then Continue;

          StreamIdx := Pos('stream', S, ObjIdx);
          if StreamIdx > 0 then
          begin
            { Confirm the stream belongs to this object: the next
              'endobj' must come after the stream, not before. Mirrors
              the bounds check in GetObjectStreamData. }
            EndObjIdx := Pos('endobj', S, ObjIdx);
            if (EndObjIdx = 0) or (StreamIdx < EndObjIdx) then
            begin
              EndstreamIdx := Pos('endstream', S, StreamIdx + 6);
              if EndstreamIdx > 0 then
              begin
                Dict := GetPrecedingDictionary(S, StreamIdx);

                DataStart := StreamIdx + 6;
                while (DataStart < EndstreamIdx) and CharInSet(S[DataStart], [#10, #13]) do
                  Inc(DataStart);

                DataLen := EndstreamIdx - DataStart;
                if DataLen > 0 then
                begin
                  SetLength(StreamBytes, DataLen);
                  Move(Bytes[DataStart - 1], StreamBytes[0], DataLen);

                  if ContainsText(Dict, '/FlateDecode') or ContainsText(Dict, '/Fl') then
                    Decompressed := DecompressFlate(StreamBytes)
                  else
                    Decompressed := StreamBytes;

                  if Length(Decompressed) > 0 then
                  begin
                    DecompressedStr := BytesToString(Decompressed);
                    M := TRegEx.Match(DecompressedStr, '\bBT\b([\s\S]*?)\bET\b', [roIgnoreCase]);
                    PrevGeo.Valid := False;
                    PrevGeo.Size := 0;
                    PrevEnd := 1;
                    while M.Success do
                    begin
                      BlockText := ParseTextOperators(M.Groups[1].Value, ResFontMap, Fonts,
                        WidthMap, WidthFonts, Geo);
                      AddTextBlock(TextBuilder, BlockText, Geo, PrevGeo,
                        Copy(DecompressedStr, PrevEnd, M.Index - PrevEnd));
                      PrevEnd := M.Index + Length(M.Value);
                      M := M.NextMatch;
                    end;
                  end;
                end;
              end;
            end;
          end;
        end;
      end
      else
      begin
        { FALLBACK: sequential stream scanning. }
        StreamPos := 1;
        PagesProcessed := 0;
        while True do
        begin
          StreamIdx := Pos('stream', S, StreamPos);
          if StreamIdx = 0 then Break;

          EndstreamIdx := Pos('endstream', S, StreamIdx + 6);
          if EndstreamIdx = 0 then
          begin
            StreamPos := StreamIdx + 6;
            Continue;
          end;

          Dict := GetPrecedingDictionary(S, StreamIdx);

          if ContainsText(Dict, '/Type/Font') or ContainsText(Dict, '/Type /Font') or
             ContainsText(Dict, '/Subtype/Image') or ContainsText(Dict, '/Subtype /Image') or
             ContainsText(Dict, '/Type/XRef') or ContainsText(Dict, '/Type /XRef') or
             ContainsText(Dict, '/Type/ObjStm') or ContainsText(Dict, '/Type /ObjStm') then
          begin
            StreamPos := EndstreamIdx + 9;
            Continue;
          end;

          DataStart := StreamIdx + 6;
          while (DataStart < EndstreamIdx) and CharInSet(S[DataStart], [#10, #13]) do
            Inc(DataStart);

          DataLen := EndstreamIdx - DataStart;
          if DataLen > 0 then
          begin
            SetLength(StreamBytes, DataLen);
            Move(Bytes[DataStart - 1], StreamBytes[0], DataLen);

            if ContainsText(Dict, '/FlateDecode') or ContainsText(Dict, '/Fl') then
              Decompressed := DecompressFlate(StreamBytes)
            else
              Decompressed := StreamBytes;

            if Length(Decompressed) > 0 then
            begin
              DecompressedStr := BytesToString(Decompressed);
              M := TRegEx.Match(DecompressedStr, '\bBT\b([\s\S]*?)\bET\b', [roIgnoreCase]);
              if M.Success then
              begin
                Inc(PagesProcessed);
                if (MaxPages > 0) and (PagesProcessed > MaxPages) then
                begin
                  Break;
                end;

                if IsPageInRange(PagesProcessed, PagesRange) then
                begin
                  PrevGeo.Valid := False;
                  PrevGeo.Size := 0;
                  PrevEnd := 1;
                  while M.Success do
                  begin
                    BlockText := ParseTextOperators(M.Groups[1].Value, ResFontMap, Fonts,
                      WidthMap, WidthFonts, Geo);
                    AddTextBlock(TextBuilder, BlockText, Geo, PrevGeo,
                      Copy(DecompressedStr, PrevEnd, M.Index - PrevEnd));
                    PrevEnd := M.Index + Length(M.Value);
                    M := M.NextMatch;
                  end;
                end;
              end;
            end;
          end;

          StreamPos := EndstreamIdx + 9;
        end;
      end;

      Text := CleanText(JoinLines(TextBuilder));
      Meta.CharCount := Length(Text);
      Meta.WordCount := CountWords(Text);

      if (Meta.PageCount = 0) and (Text <> '') then
        Meta.PageCount := 1;

      Result := True;
    finally
      TextBuilder.Free;
      if Assigned(ContentIDs) then
        ContentIDs.Free;
      WidthMap.Free;
      WidthFonts.Free;
      ResFontMap.Free;
      Fonts.Free;
      ObjIndex.Free;
    end;
  except
    on E: Exception do
    begin
      Result := False;
    end;
  end;
end;

end.
