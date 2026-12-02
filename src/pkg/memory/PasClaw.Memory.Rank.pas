(*
  PasClaw.Memory.Rank - the ordering memory_search applies after
  retrieval, whichever backend answered (keyword-only FTS5, or the hybrid
  keyword + vector store with its optional cross-encoder rerank).

  Retrieval ranks by relevance alone, and a memory directory is mostly
  daily notes: the same fact restated on several days, and a note from
  four months ago tying with yesterday's. Two passes fix that, the shape
  OpenClaw's memory search settled on:

    1. Recency decay. A dated daily note -- `YYYY-MM-DD.md` or
       `YYYY-MM-DD-<slug>.md` -- loses half its weight every
       RecencyHalfLifeDays. Everything else is evergreen: MEMORY.md,
       USER.md, SOUL.md and any undated note keep full weight, because
       they are where durable things are meant to live.

    2. Duplicate filtering. A hit whose words overlap a better-placed
       hit's by NearDuplicateJaccard or more is dropped; the rest are
       picked by maximal marginal relevance (MMR) -- relevance weighed
       against overlap with what is already picked (MMRLambda), so a
       distinct, slightly weaker note beats a third copy of the top one.

  A hit under MinRelativeRelevance of the best one is dropped first --
  with fewer relevant notes than K, the rest of the list was filler. The
  caller fetches a wider candidate pool (MemorySearchPool) so there is
  something left after the copies go. Scores from either backend are
  scaled against the best hit (BM25 is lower-is-better, RRF and the
  reranker higher-is-better), so the decay multiplies a 0..1 relevance.
  Pure functions over the hit list; no I/O.
*)
unit PasClaw.Memory.Rank;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils,
  PasClaw.Memory.Index;

const
  RecencyHalfLifeDays  = 30;
  MMRLambda            = 0.7;
  NearDuplicateJaccard = 0.9;
  { A hit scoring under this share of the best one is noise, not a
    weaker match: with the reranker on, an unrelated note scores ~0.
    Applied before the decay, so an old note is never cut for its age. }
  MinRelativeRelevance = 0.02;

(* The date in a daily note's file name -- 2026-12-01.md, or
   2026-12-01-standup.md. False for anything else (MEMORY.md, an undated
   note, a name whose date isn't a real day). *)
function NoteDateOf(const Path: string; out D: TDateTime): Boolean;

(* How much of its weight a hit from Path keeps on Today: 0.5 per
   RecencyHalfLifeDays of age for a dated note, 1 for an evergreen one or
   a date that isn't in the past. *)
function RecencyFactor(const Path: string; Today: TDateTime): Double;

(* Word overlap of two snippets: |A and B| / |A or B| over their
   lower-cased words. 0 when either has none. *)
function TokenJaccard(const A, B: string): Double;

(* The candidate count to ask the backend for when K results are wanted:
   three times K, at least 15, at most 50. *)
function MemorySearchPool(K: Integer): Integer;

(* Hits, best first, re-ranked: relevance scaled to the best hit (BM25
   when LowerIsBetter, else higher-is-better), hits under
   MinRelativeRelevance of it dropped, times RecencyFactor, then
   near-duplicates dropped and the rest picked by MMR, at most K. Each
   returned hit's Score is its decayed relevance, 0..1. *)
function RankMemoryHits(const Hits: TMemoryHitArray; LowerIsBetter: Boolean;
                        Today: TDateTime; K: Integer): TMemoryHitArray;

implementation

uses
  Classes, Math, DateUtils;

function IsDigitAt(const S: string; i: Integer): Boolean;
begin
  Result := (i >= 1) and (i <= Length(S)) and (S[i] >= '0') and (S[i] <= '9');
end;

function NoteDateOf(const Path: string; out D: TDateTime): Boolean;
const
  DigitAt: array[0..7] of Integer = (1, 2, 3, 4, 6, 7, 9, 10);
var
  Name: string;
  i, Y, M, Dd: Integer;
begin
  Result := False;
  D := 0;
  Name := ExtractFileName(StringReplace(Path, '\', '/', [rfReplaceAll]));
  i := LastDelimiter('/', Name);
  if i > 0 then Name := Copy(Name, i + 1, MaxInt);
  if not SameText(ExtractFileExt(Name), '.md') then Exit;
  { YYYY-MM-DD then '.' (the extension) or '-' (a slug). }
  if Length(Name) < 13 then Exit;
  for i := 0 to High(DigitAt) do
    if not IsDigitAt(Name, DigitAt[i]) then Exit;
  if (Name[5] <> '-') or (Name[8] <> '-') then Exit;
  if not ((Name[11] = '.') or (Name[11] = '-')) then Exit;
  Y  := StrToInt(Copy(Name, 1, 4));
  M  := StrToInt(Copy(Name, 6, 2));
  Dd := StrToInt(Copy(Name, 9, 2));
  Result := TryEncodeDate(Y, M, Dd, D);
end;

function RecencyFactor(const Path: string; Today: TDateTime): Double;
var
  D: TDateTime;
  Age: Integer;
begin
  Result := 1.0;
  if not NoteDateOf(Path, D) then Exit;
  Age := Trunc(Today) - Trunc(D);
  if Age <= 0 then Exit;
  Result := Power(0.5, Age / RecencyHalfLifeDays);
end;

{ The snippet's distinct lower-cased words, sorted. Bytes >= 128 count as
  word characters, so a UTF-8 word stays one word. }
function WordSet(const S: string): TStringList;
var
  i, Start: Integer;
  L: string;

  procedure Flush(EndAt: Integer);
  begin
    if EndAt > Start then Result.Add(Copy(L, Start, EndAt - Start));
  end;

begin
  Result := TStringList.Create;
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
  Result.CaseSensitive := True;
  L := LowerCase(S);
  Start := 1;
  for i := 1 to Length(L) do
    if not ((L[i] >= 'a') and (L[i] <= 'z') or (L[i] >= '0') and (L[i] <= '9')
            or (Ord(L[i]) >= 128)) then
    begin
      Flush(i);
      Start := i + 1;
    end;
  Flush(Length(L) + 1);
end;

function SetJaccard(A, B: TStringList): Double;
var
  i, Both: Integer;
begin
  Result := 0;
  if (A.Count = 0) or (B.Count = 0) then Exit;
  Both := 0;
  for i := 0 to A.Count - 1 do
    if B.IndexOf(A[i]) >= 0 then Inc(Both);
  Result := Both / (A.Count + B.Count - Both);
end;

function TokenJaccard(const A, B: string): Double;
var
  SA, SB: TStringList;
begin
  SA := WordSet(A);
  SB := WordSet(B);
  try
    Result := SetJaccard(SA, SB);
  finally
    SA.Free;
    SB.Free;
  end;
end;

function MemorySearchPool(K: Integer): Integer;
begin
  Result := K * 3;
  if Result < 15 then Result := 15;
  if Result > 50 then Result := 50;
end;

function RankMemoryHits(const Hits: TMemoryHitArray; LowerIsBetter: Boolean;
                        Today: TDateTime; K: Integer): TMemoryHitArray;
var
  N, i, j, Pick, Count: Integer;
  Best, Sim, MaxSim, Val, PickVal: Double;
  Scaled: Boolean;
  Rel: array of Double;
  Taken, Dropped: array of Boolean;
  Words: array of TStringList;
  Chosen: array of Integer;
begin
  SetLength(Result, 0);
  N := Length(Hits);
  if (N = 0) or (K <= 0) then Exit;

  { Relevance 0..1, scaled to the best hit. Both kinds of score keep their
    sign across a result list (BM25 negative, RRF and rerank positive), so
    Score / Best is 1 for the best and smaller for the rest. A list that
    breaks that (a zero, a mixed sign) falls back to its order. }
  Best := Hits[0].Score;
  for i := 1 to N - 1 do
    if (LowerIsBetter and (Hits[i].Score < Best)) or
       ((not LowerIsBetter) and (Hits[i].Score > Best)) then
      Best := Hits[i].Score;
  Scaled := Best <> 0;
  if Scaled then
    for i := 0 to N - 1 do
      if Hits[i].Score * Best <= 0 then Scaled := False;

  SetLength(Rel, N);
  SetLength(Words, N);
  SetLength(Taken, N);
  SetLength(Dropped, N);
  for i := 0 to N - 1 do
  begin
    if Scaled then Rel[i] := Min(1.0, Hits[i].Score / Best)
              else Rel[i] := 1.0 - i / N;
    Dropped[i] := Scaled and (Rel[i] < MinRelativeRelevance);   { noise }
    Rel[i] := Rel[i] * RecencyFactor(Hits[i].Path, Today);
  end;

  SetLength(Chosen, 0);
  try
    for i := 0 to N - 1 do
      Words[i] := WordSet(Hits[i].Snippet);

    Count := 0;
    while Count < K do
    begin
      Pick := -1;
      PickVal := 0;
      for i := 0 to N - 1 do
      begin
        if Taken[i] or Dropped[i] then Continue;
        MaxSim := 0;
        for j := 0 to High(Chosen) do
        begin
          Sim := SetJaccard(Words[i], Words[Chosen[j]]);
          if Sim > MaxSim then MaxSim := Sim;
        end;
        if MaxSim >= NearDuplicateJaccard then
        begin
          Dropped[i] := True;   { the same note again }
          Continue;
        end;
        Val := MMRLambda * Rel[i] - (1 - MMRLambda) * MaxSim;
        if (Pick < 0) or (Val > PickVal) then
        begin
          Pick := i;
          PickVal := Val;
        end;
      end;
      if Pick < 0 then Break;
      Taken[Pick] := True;
      SetLength(Chosen, Length(Chosen) + 1);
      Chosen[High(Chosen)] := Pick;
      Inc(Count);
    end;
  finally
    for i := 0 to N - 1 do Words[i].Free;
  end;

  SetLength(Result, Length(Chosen));
  for i := 0 to High(Chosen) do
  begin
    Result[i] := Hits[Chosen[i]];
    Result[i].Score := Rel[Chosen[i]];
  end;
end;

end.
