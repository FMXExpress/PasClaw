unit PasClaw.Sherpa.Text;

(*
  Text made sayable for the Kokoro and Piper voices (PasClaw.Sherpa).

  Those voices turn words into sounds by looking each one up in a
  pronunciation lexicon, and say nothing at all for what is not in it:
  "37", "$15", "2.5", "PasClaw", "README.md" would all be skipped without
  a word. So before the text goes to them:

    - numbers are written out: 37 -> thirty seven, 2.5 -> two point five,
      $15 -> fifteen dollars, 50% -> fifty percent, 3rd -> third, 2026 ->
      twenty twenty six, 3:45 -> three forty five, -5 -> minus five;
    - a word the lexicon does not have is broken where its capitals say
      (PasClaw -> Pas Claw, HTTPServer -> HTTP Server), then into words
      the lexicon does have (gridrocket -> grid rocket), or said without an
      ending the lexicon lacks (oranges -> orange), and what is still
      unknown is spelled out letter by letter (JSON -> J S O N);
    - e.g. and i.e. are said as "for example" and "that is";
    - marks between words are said or dropped: README.md -> readme dot md,
      a/b -> a slash b, snake_case -> snake case, a@b -> a at b.

  English only, like the voices.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

{ 0 .. 999,999,999,999,999 in words: "one hundred twenty three". }
function NumberWords(N: Int64): string;
{ "first", "twenty third", ... }
function OrdinalWords(N: Int64): string;

(* The lexicon file's words (lower case, sorted, for Find). Loaded once per
   file and kept; nil when the file cannot be read. Do not free it. *)
function SherpaLexiconWords(const Path: string): TStringList;

(* Text as the voice can say all of it. Lex is the voice's lexicon words
   (nil: only the numbers and marks are done, every word is kept). *)
function SherpaSayable(const Text: string; Lex: TStringList): string;

implementation

uses
  SyncObjs;

const
  Ones: array[0..19] of string = ('zero', 'one', 'two', 'three', 'four', 'five',
    'six', 'seven', 'eight', 'nine', 'ten', 'eleven', 'twelve', 'thirteen',
    'fourteen', 'fifteen', 'sixteen', 'seventeen', 'eighteen', 'nineteen');
  Tens: array[2..9] of string = ('twenty', 'thirty', 'forty', 'fifty', 'sixty',
    'seventy', 'eighty', 'ninety');
  OrdOnes: array[0..19] of string = ('zeroth', 'first', 'second', 'third', 'fourth',
    'fifth', 'sixth', 'seventh', 'eighth', 'ninth', 'tenth', 'eleventh', 'twelfth',
    'thirteenth', 'fourteenth', 'fifteenth', 'sixteenth', 'seventeenth',
    'eighteenth', 'nineteenth');
  OrdTens: array[2..9] of string = ('twentieth', 'thirtieth', 'fortieth', 'fiftieth',
    'sixtieth', 'seventieth', 'eightieth', 'ninetieth');
  Scales: array[1..4] of string = ('thousand', 'million', 'billion', 'trillion');

var
  LexLock: TCriticalSection;
  LexPaths: TStringList = nil;     { path -> its words }

function Below1000(N: Integer): string;
begin
  Result := '';
  if N >= 100 then
  begin
    Result := Ones[N div 100] + ' hundred';
    N := N mod 100;
    if N = 0 then Exit;
    Result := Result + ' ';
  end;
  if N < 20 then
    Result := Result + Ones[N]
  else
  begin
    Result := Result + Tens[N div 10];
    if N mod 10 <> 0 then Result := Result + ' ' + Ones[N mod 10];
  end;
end;

function NumberWords(N: Int64): string;
var
  Parts: array[0..4] of Integer;
  I: Integer;
begin
  if N < 0 then Exit('minus ' + NumberWords(-N));
  if N = 0 then Exit(Ones[0]);
  for I := 0 to 4 do
  begin
    Parts[I] := N mod 1000;
    N := N div 1000;
  end;
  Result := '';
  for I := 4 downto 0 do
    if Parts[I] <> 0 then
    begin
      if Result <> '' then Result := Result + ' ';
      Result := Result + Below1000(Parts[I]);
      if I > 0 then Result := Result + ' ' + Scales[I];
    end;
end;

function OrdinalWords(N: Int64): string;
var
  Last: Integer;
  Head: Int64;
begin
  if N < 20 then Exit(OrdOnes[N]);
  Last := N mod 100;
  Head := N - Last;
  if Last = 0 then
  begin
    { hundredth, thousandth, millionth: the cardinal with th }
    Result := NumberWords(N) + 'th';
    Exit;
  end;
  if Head > 0 then Result := NumberWords(Head) + ' ' else Result := '';
  if Last < 20 then
    Result := Result + OrdOnes[Last]
  else if Last mod 10 = 0 then
    Result := Result + OrdTens[Last div 10]
  else
    Result := Result + Tens[Last div 10] + ' ' + OrdOnes[Last mod 10];
end;

function SherpaLexiconWords(const Path: string): TStringList;
var
  I, P: Integer;
  Raw, Words: TStringList;
  Ln: string;
begin
  Result := nil;
  LexLock.Acquire;
  try
    if LexPaths = nil then LexPaths := TStringList.Create;
    I := LexPaths.IndexOf(Path);
    if I >= 0 then Exit(TStringList(LexPaths.Objects[I]));
    if not FileExists(Path) then Exit;
    Raw := TStringList.Create;
    Words := TStringList.Create;
    try
      try
        Raw.LoadFromFile(Path {$IFNDEF FPC}, TEncoding.UTF8{$ENDIF});
      except
        Words.Free;
        Exit;
      end;
      Words.CaseSensitive := True;
      for I := 0 to Raw.Count - 1 do
      begin
        Ln := Raw[I];
        if (Ln = '') or (Ln[1] = '#') then Continue;
        P := Pos(' ', Ln);
        if P > 1 then Words.Add(Copy(Ln, 1, P - 1));
      end;
      Words.Sort;
      Words.Sorted := True;
    finally
      Raw.Free;
    end;
    LexPaths.AddObject(Path, Words);
    Result := Words;
  finally
    LexLock.Release;
  end;
end;

{ ---------------------------------------------------------------- words -- }

function IsDigit(C: Char): Boolean;
begin
  Result := (C >= '0') and (C <= '9');
end;

function IsUpper(C: Char): Boolean;
begin
  Result := (C >= 'A') and (C <= 'Z');
end;

function IsLower(C: Char): Boolean;
begin
  Result := (C >= 'a') and (C <= 'z');
end;

{ a letter: ASCII ones, and everything beyond ASCII (accented letters and
  the rest go through as they are) }
function IsLetter(C: Char): Boolean;
begin
  Result := IsUpper(C) or IsLower(C) or (Ord(C) > 127);
end;

function Known(Lex: TStringList; const W: string): Boolean;
var
  I: Integer;
begin
  Result := (Lex = nil) or Lex.Find(LowerCase(W), I);
end;

function Spelled(const W: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(W) do
  begin
    if Result <> '' then Result := Result + ' ';
    Result := Result + UpCase(W[I]);
  end;
end;

(* W as words the lexicon has, joined by spaces: the fewest pieces, each at
   least MinLen long. '' when it cannot be done. *)
function Segmented(Lex: TStringList; const W: string; MinLen: Integer): string;
var
  N, I, J: Integer;
  Cost: array of Integer;
  From_: array of Integer;
begin
  Result := '';
  N := Length(W);
  if (N < MinLen * 2) or (N > 40) then Exit;
  SetLength(Cost, N + 1);
  SetLength(From_, N + 1);
  for I := 1 to N do Cost[I] := MaxInt;
  Cost[0] := 0;
  for I := MinLen to N do
    for J := 0 to I - MinLen do
      if (Cost[J] < MaxInt) and (Cost[J] + 1 < Cost[I]) and
         Known(Lex, Copy(W, J + 1, I - J)) then
      begin
        Cost[I] := Cost[J] + 1;
        From_[I] := J;
      end;
  if (Cost[N] = MaxInt) or (Cost[N] > 4) then Exit;
  I := N;
  while I > 0 do
  begin
    if Result <> '' then Result := ' ' + Result;
    Result := Copy(W, From_[I] + 1, I - From_[I]) + Result;
    I := From_[I];
  end;
end;

(* The word without its ending, when the lexicon has that: "oranges" is not
   in every lexicon but "orange" is. The ending is lost, the word is said;
   '' when no shorter form is known. *)
function Stemmed(Lex: TStringList; const W: string): string;
var
  L: string;
  N: Integer;
  function Try_(const Cand: string): Boolean;
  begin
    Result := (Length(Cand) >= 3) and Known(Lex, Cand);
    if Result then Stemmed := Copy(W, 1, Length(Cand) - 1) + Cand[Length(Cand)];
  end;
begin
  Result := '';
  L := LowerCase(W);
  N := Length(L);
  if N < 4 then Exit;
  if Copy(L, N - 2, 3) = 'ies' then
  begin
    if Known(Lex, Copy(L, 1, N - 3) + 'y') then Exit(Copy(W, 1, N - 3) + 'y');
  end;
  if (Copy(L, N - 1, 2) = 'es') and Try_(Copy(L, 1, N - 2)) then Exit;
  if (L[N] = 's') and Try_(Copy(L, 1, N - 1)) then Exit;
  if Copy(L, N - 1, 2) = 'ed' then
  begin
    if Try_(Copy(L, 1, N - 1)) then Exit;          { baked -> bake }
    if Try_(Copy(L, 1, N - 2)) then Exit;          { walked -> walk }
  end;
  if Copy(L, N - 2, 3) = 'ing' then
  begin
    if Try_(Copy(L, 1, N - 3)) then Exit;          { walking -> walk }
    if Known(Lex, Copy(L, 1, N - 3) + 'e') then Exit(Copy(W, 1, N - 3) + 'e');   { baking -> bake }
  end;
  if (Copy(L, N - 1, 2) = 'ly') and Try_(Copy(L, 1, N - 2)) then Exit;
end;

{ one run of ASCII letters the lexicon does not have as it is }
function SayPiece(Lex: TStringList; const W: string): string;
var
  AllCaps: Boolean;
  I: Integer;
begin
  if Known(Lex, W) then Exit(W);
  Result := Stemmed(Lex, W);
  if Result <> '' then Exit;
  AllCaps := True;
  for I := 1 to Length(W) do
    if not IsUpper(W[I]) then AllCaps := False;
  { an abbreviation: its letters }
  if AllCaps and (Length(W) <= 6) then Exit(Spelled(W));
  Result := Segmented(Lex, W, 3);
  if Result = '' then Result := Segmented(Lex, W, 2);
  if Result = '' then Result := Spelled(W);
end;

{ a word (letters, maybe an apostrophe) the lexicon may not have }
function SayWord(Lex: TStringList; const W: string): string;
var
  I, Start: Integer;
  Base, Piece: string;
  Plain: Boolean;
begin
  if Known(Lex, W) then Exit(W);
  { beyond ASCII: not this lexicon's to judge }
  Plain := True;
  for I := 1 to Length(W) do
    if (Ord(W[I]) > 127) then Plain := False;
  if not Plain then Exit(W);
  { possessive and the like: the word, then what the lexicon has for the rest }
  I := Pos('''', W);
  if I > 1 then
  begin
    Base := Copy(W, 1, I - 1);
    Result := SayWord(Lex, Base);
    if Known(Lex, Base + Copy(W, I + 1, MaxInt)) and (Result = Base) then
      Result := Base + Copy(W, I + 1, MaxInt);
    Exit;
  end;
  if I = 1 then Exit(SayWord(Lex, Copy(W, 2, MaxInt)));
  { where the capitals break it: aB | Ab after capitals }
  Result := '';
  Start := 1;
  for I := 2 to Length(W) + 1 do
    if (I > Length(W)) or
       (IsLower(W[I - 1]) and IsUpper(W[I])) or
       (IsUpper(W[I - 1]) and IsUpper(W[I]) and (I < Length(W)) and IsLower(W[I + 1])) then
    begin
      Piece := Copy(W, Start, I - Start);
      if Piece <> '' then
      begin
        if Result <> '' then Result := Result + ' ';
        Result := Result + SayPiece(Lex, Piece);
      end;
      Start := I;
    end;
end;

{ -------------------------------------------------------------- numbers -- }

function DigitsSpoken(const D: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(D) do
    if IsDigit(D[I]) then
    begin
      if Result <> '' then Result := Result + ' ';
      Result := Result + Ones[Ord(D[I]) - Ord('0')];
    end;
end;

{ an unsigned whole number, as text with no commas }
function WholeSpoken(const D: string): string;
begin
  { too long for words, or an identifier with leading zeros: digit by digit }
  if (Length(D) > 15) or ((Length(D) > 1) and (D[1] = '0')) then
    Result := DigitsSpoken(D)
  else
    Result := NumberWords(StrToInt64(D));
end;

function YearSpoken(Y: Integer): string;
begin
  if Y mod 100 = 0 then
  begin
    if Y mod 1000 = 0 then Exit(NumberWords(Y));
    Exit(NumberWords(Y div 100) + ' hundred');
  end;
  if (Y >= 2000) and (Y <= 2009) then Exit(NumberWords(Y));
  Result := NumberWords(Y div 100) + ' ';
  if Y mod 100 < 10 then Result := Result + 'oh ';
  Result := Result + NumberWords(Y mod 100);
end;

function SherpaSayable(const Text: string; Lex: TStringList): string;
var
  I, J, N, K: Integer;
  C: Char;
  Whole, Frac, Word_, Money, Suffix: string;
  Commas: Boolean;

  procedure Put(const S: string);
  begin
    if S = '' then Exit;
    if (Result <> '') and (Result[Length(Result)] <> ' ') and (S[1] <> ' ') then
      Result := Result + ' ';
    Result := Result + S;
  end;

  function Peek(At: Integer): Char;
  begin
    if (At >= 1) and (At <= N) then Result := Text[At] else Result := #0;
  end;

begin
  Result := '';
  N := Length(Text);
  I := 1;
  while I <= N do
  begin
    C := Text[I];

    { ---- a number, maybe with a currency sign before it ---- }
    Money := '';
    if (C = '$') and IsDigit(Peek(I + 1)) then
    begin
      Money := 'dollars';
      Inc(I);
      C := Text[I];
    end;
    (* -5: a minus when it starts a number (nothing or a space, bracket or
       sign before it); 3-5 and a-5 stay a range and a name *)
    if (Money = '') and (C = '-') and IsDigit(Peek(I + 1)) and
       ((I = 1) or CharInSet(Peek(I - 1), [' ', #9, #10, #13, '(', '[', '=', ':', ',', '$'])) then
    begin
      Put('minus');
      Inc(I);
      C := Text[I];
    end;
    if IsDigit(C) then
    begin
      J := I;
      Whole := '';
      Commas := False;
      while (J <= N) and (IsDigit(Text[J]) or
            ((Text[J] = ',') and IsDigit(Peek(J + 1)) and IsDigit(Peek(J + 2)) and
             IsDigit(Peek(J + 3)) and not IsDigit(Peek(J + 4)))) do
      begin
        if Text[J] = ',' then Commas := True else Whole := Whole + Text[J];
        Inc(J);
      end;
      Frac := '';
      if (Peek(J) = '.') and IsDigit(Peek(J + 1)) and
         not ((Peek(I - 1) = '.') and IsDigit(Peek(I - 2))) then
      begin
        K := J + 1;
        while (K <= N) and IsDigit(Text[K]) do Inc(K);
        { 1.2.3 is a version, said part by part; 2.5 is a decimal }
        if Peek(K) <> '.' then
        begin
          Frac := Copy(Text, J + 1, K - J - 1);
          J := K;
        end;
      end;
      { 3:45 }
      if (Frac = '') and (Money = '') and (Length(Whole) <= 2) and (Peek(J) = ':') and
         IsDigit(Peek(J + 1)) and IsDigit(Peek(J + 2)) and not IsDigit(Peek(J + 3)) and
         (StrToInt(Whole) <= 24) then
      begin
        Put(NumberWords(StrToInt(Whole)));
        K := StrToInt(Copy(Text, J + 1, 2));
        if K = 0 then Put('o''clock')
        else if K < 10 then Put('oh ' + NumberWords(K))
        else Put(NumberWords(K));
        I := J + 3;
        Continue;
      end;
      { 1st 2nd 3rd 4th }
      Suffix := LowerCase(Copy(Text, J, 2));
      if (Frac = '') and (Money = '') and (Length(Whole) <= 15) and
         ((Suffix = 'st') or (Suffix = 'nd') or (Suffix = 'rd') or (Suffix = 'th')) and
         not IsLetter(Peek(J + 2)) then
      begin
        Put(OrdinalWords(StrToInt64(Whole)));
        I := J + 2;
        Continue;
      end;
      if (Frac = '') and (Money = '') and not Commas and (Length(Whole) = 4) and
         (StrToInt(Whole) >= 1900) and (StrToInt(Whole) <= 2099) and (Peek(J) <> '%') then
        Put(YearSpoken(StrToInt(Whole)))
      else
      begin
        Put(WholeSpoken(Whole));
        if Frac <> '' then Put('point ' + DigitsSpoken(Frac));
      end;
      if Money <> '' then
      begin
        if (Whole = '1') and (Frac = '') then Put('dollar') else Put(Money);
      end;
      if Peek(J) = '%' then
      begin
        Put('percent');
        Inc(J);
      end;
      I := J;
      Continue;
    end;

    { ---- a word ---- }
    if IsLetter(C) then
    begin
      J := I;
      while (J <= N) and (IsLetter(Text[J]) or
            ((Text[J] = '''') and IsLetter(Peek(J + 1)) and (J > I))) do Inc(J);
      Word_ := Copy(Text, I, J - I);
      { e.g. and i.e., which no lexicon has }
      if (Length(Word_) = 1) and (Peek(J) = '.') and (Peek(J + 2) = '.') and
         not IsLetter(Peek(I - 1)) and not IsLetter(Peek(J + 3)) and
         ((LowerCase(Word_ + Peek(J + 1)) = 'eg') or (LowerCase(Word_ + Peek(J + 1)) = 'ie')) then
      begin
        if LowerCase(Word_) = 'e' then Put('for example') else Put('that is');
        I := J + 3;
        Continue;
      end;
      { CPUs, URLs: the letters; the plural is not worth an "ess" }
      if (Length(Word_) >= 3) and (Word_[Length(Word_)] = 's') and not Known(Lex, Word_) then
      begin
        K := 1;
        while (K < Length(Word_)) and IsUpper(Word_[K]) do Inc(K);
        if K = Length(Word_) then Word_ := Copy(Word_, 1, Length(Word_) - 1);
      end;
      Put(SayWord(Lex, Word_));
      I := J;
      Continue;
    end;

    { ---- marks ---- }
    case C of
      '.':
        { between two letters or digits it is said; at the end of a sentence it stays }
        if (IsLetter(Peek(I - 1)) or IsDigit(Peek(I - 1))) and
           (IsLetter(Peek(I + 1)) or IsDigit(Peek(I + 1))) then
          Put('dot')
        else
          Result := Result + '.';
      '/':
        if (IsLetter(Peek(I - 1)) or IsDigit(Peek(I - 1))) and
           (IsLetter(Peek(I + 1)) or IsDigit(Peek(I + 1))) then
          Put('slash')
        else
          Result := Result + ' ';
      '_', '-', '\', '|', '*', '`', '"', '(', ')', '[', ']', '{', '}', '<', '>', '~', '^':
        Result := Result + ' ';
      '@': Put('at');
      '&': Put('and');
      '+': Put('plus');
      '=': Put('equals');
      '%': Put('percent');
      '#':
        if IsDigit(Peek(I + 1)) then Put('number') else Result := Result + ' ';
      '$': Put('dollars');
      #9, #10, #13: Result := Result + ' ';
    else
      Result := Result + C;
    end;
    Inc(I);
  end;
  { single spaces, none before the marks that end a clause }
  Word_ := '';
  for I := 1 to Length(Result) do
  begin
    C := Result[I];
    if (C = ' ') and ((Word_ = '') or (Word_[Length(Word_)] = ' ')) then Continue;
    if CharInSet(C, ['.', ',', '!', '?', ';', ':']) and (Word_ <> '') and
       (Word_[Length(Word_)] = ' ') then
      SetLength(Word_, Length(Word_) - 1);
    Word_ := Word_ + C;
  end;
  Result := Trim(Word_);
end;

initialization
  LexLock := TCriticalSection.Create;

finalization
  LexLock.Free;

end.
