program memory_rank_tests;
(*
  PasClaw.Memory.Rank -- the ordering memory_search applies after
  retrieval: recency decay on dated daily notes, evergreen MEMORY.md /
  USER.md / undated notes, and duplicate filtering (a near-copy dropped,
  MMR between the rest). Pure functions; no index, no files.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, DateUtils,
  PasClaw.Memory.Index,
  PasClaw.Memory.Rank;

var
  Failures: Integer = 0;
  Today: TDateTime;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

function Near(A, B: Double): Boolean;
begin
  Result := Abs(A - B) < 0.001;
end;

function DayName(DaysAgo: Integer): string;
begin
  Result := FormatDateTime('yyyy"-"mm"-"dd', IncDay(Today, -DaysAgo)) + '.md';
end;

function Hit(const Path, Snippet: string; Score: Double): TMemoryHit;
begin
  Result.Path := Path;
  Result.Snippet := Snippet;
  Result.Score := Score;
end;

procedure TestNoteDates;
var D: TDateTime;
begin
  WriteLn('which files are dated');
  Check(NoteDateOf('/h/ws/memory/2026-12-01.md', D) and (D = EncodeDate(2026, 12, 1)),
        'a daily note: 2026-12-01.md');
  Check(NoteDateOf('2026-11-30-standup.md', D) and (D = EncodeDate(2026, 11, 30)),
        'a dated note with a slug: 2026-11-30-standup.md');
  Check(NoteDateOf('C:\h\memory\2026-01-05.md', D), 'a Windows path');
  Check(not NoteDateOf('MEMORY.md', D), 'MEMORY.md is not dated');
  Check(not NoteDateOf('USER.md', D), 'USER.md is not dated');
  Check(not NoteDateOf('deploy-notes.md', D), 'an undated note is not');
  Check(not NoteDateOf('2026-13-45.md', D), 'a date that is no real day is not');
  Check(not NoteDateOf('2026-12-01.txt', D), 'not a .md file');
  Check(not NoteDateOf('2026-12-01x.md', D), 'a date run into other text is not');
end;

procedure TestRecency;
begin
  WriteLn('recency decay');
  Check(Near(RecencyFactor(DayName(0), Today), 1.0), 'today''s note keeps its weight');
  Check(Near(RecencyFactor(DayName(30), Today), 0.5), 'a 30-day-old note keeps half');
  Check(Near(RecencyFactor(DayName(60), Today), 0.25), 'a 60-day-old note keeps a quarter');
  Check(Near(RecencyFactor('MEMORY.md', Today), 1.0), 'MEMORY.md is evergreen');
  Check(Near(RecencyFactor('deploy-notes.md', Today), 1.0), 'an undated note is evergreen');
  Check(Near(RecencyFactor(DayName(-3), Today), 1.0), 'a note dated in the future is not boosted');
end;

procedure TestJaccard;
begin
  WriteLn('word overlap');
  Check(Near(TokenJaccard('The staging server is kestrel.', 'the STAGING server is Kestrel'), 1.0),
        'case and punctuation ignored');
  Check(Near(TokenJaccard('alpha beta', 'gamma delta'), 0.0), 'no shared words: 0');
  Check(Near(TokenJaccard('a b c d', 'a b'), 0.5), 'half the words: 0.5');
  Check(Near(TokenJaccard('', 'anything'), 0.0), 'an empty snippet: 0');
end;

procedure TestPool;
begin
  WriteLn('candidate pool');
  Check(MemorySearchPool(5) = 15, 'k=5 asks for 15');
  Check(MemorySearchPool(10) = 30, 'k=10 asks for 30');
  Check(MemorySearchPool(25) = 50, 'k=25 asks for at most 50');
end;

procedure TestNewerWins;
var H, R: TMemoryHitArray;
begin
  WriteLn('a recent note beats an old one that matched as well');
  SetLength(H, 2);
  { BM25: lower is better. The old note matched slightly better. }
  H[0] := Hit(DayName(120), 'kestrel had its disk replaced', -5.2);
  H[1] := Hit(DayName(1), 'kestrel was rebooted after the kernel upgrade', -5.0);
  R := RankMemoryHits(H, True, Today, 2);
  Check((Length(R) = 2) and (R[0].Path = DayName(1)), 'yesterday''s note first');
  Check((Length(R) = 2) and (R[0].Score > R[1].Score), 'scores follow the order');
  Check((Length(R) = 2) and (R[0].Score <= 1.0) and (R[1].Score > 0), 'scores are 0..1');
end;

procedure TestEvergreenWins;
var H, R: TMemoryHitArray;
begin
  WriteLn('MEMORY.md outranks an old note that scored higher');
  SetLength(H, 2);
  { Higher is better (RRF / rerank). }
  H[0] := Hit(DayName(90), 'the deploy target is a Raspberry Pi 4', 0.033);
  H[1] := Hit('/h/memory/MEMORY.md', 'Deploys go to the Raspberry Pi in the hall', 0.028);
  R := RankMemoryHits(H, False, Today, 2);
  Check((Length(R) = 2) and (ExtractFileName(R[0].Path) = 'MEMORY.md'), 'MEMORY.md first');
end;

procedure TestDuplicatesDropped;
var H, R: TMemoryHitArray;
begin
  WriteLn('copies of one note give way to a different one');
  SetLength(H, 4);
  H[0] := Hit(DayName(3), '- The staging server is called kestrel and runs Debian.', -6.0);
  H[1] := Hit(DayName(4), '- The staging server is called kestrel and runs Debian.', -6.0);
  H[2] := Hit(DayName(5), '- the staging server is called Kestrel, and runs Debian', -6.0);
  H[3] := Hit(DayName(6), '- kestrel needs a reboot after kernel upgrades', -4.0);
  R := RankMemoryHits(H, True, Today, 3);
  Check(Length(R) = 2, 'three copies count once: 2 results for k=3 (got ' +
        IntToStr(Length(R)) + ')');
  Check((Length(R) = 2) and (R[0].Path = DayName(3)), 'the newest copy is the one kept');
  Check((Length(R) = 2) and (R[1].Path = DayName(6)), 'the different note is the second');
end;

procedure TestMMRPrefersDistinct;
var H, R: TMemoryHitArray;
begin
  WriteLn('a distinct note beats a heavy overlap with the first');
  SetLength(H, 3);
  H[0] := Hit('a.md', 'postgres backups run nightly at two from cron on the db host', 1.0);
  H[1] := Hit('b.md', 'postgres backups run nightly at two from cron on the db box', 0.95);
  H[2] := Hit('c.md', 'restore drills happen every quarter', 0.7);
  R := RankMemoryHits(H, False, Today, 2);
  Check((Length(R) = 2) and (R[0].Path = 'a.md') and (R[1].Path = 'c.md'),
        'second place goes to the note that adds something');
end;

procedure TestNoiseDropped;
var H, R: TMemoryHitArray;
begin
  WriteLn('noise under 2% of the best match is dropped, an old match is not');
  SetLength(H, 3);
  { Cross-encoder scores: an unrelated note scores ~0. }
  H[0] := Hit('MEMORY.md', 'production runs on a raspberry pi', 0.91);
  H[1] := Hit(DayName(200), 'the pi was moved to the hall closet', 0.40);
  H[2] := Hit(DayName(1), 'standup notes about the release checklist', 0.004);
  R := RankMemoryHits(H, False, Today, 3);
  Check(Length(R) = 2, 'the unrelated note is gone (got ' + IntToStr(Length(R)) + ')');
  Check((Length(R) = 2) and (R[1].Path = DayName(200)),
        'the 200-day-old match stays, decayed, not cut for its age');
end;

procedure TestKAndEdgeCases;
var H, R: TMemoryHitArray;
begin
  WriteLn('k and edge cases');
  SetLength(H, 0);
  Check(Length(RankMemoryHits(H, True, Today, 5)) = 0, 'no hits, no results');
  SetLength(H, 3);
  H[0] := Hit('x.md', 'one', -3);
  H[1] := Hit('y.md', 'two', -2);
  H[2] := Hit('z.md', 'three', -1);
  R := RankMemoryHits(H, True, Today, 2);
  Check((Length(R) = 2) and (R[0].Path = 'x.md') and (R[1].Path = 'y.md'),
        'k cuts the list; BM25 order kept for undated notes');
  { A list whose scores can't be scaled (a zero) keeps its order. }
  H[0] := Hit('x.md', 'one', 0);
  H[1] := Hit('y.md', 'two', 0);
  H[2] := Hit('z.md', 'three', 0);
  R := RankMemoryHits(H, False, Today, 3);
  Check((Length(R) = 3) and (R[0].Path = 'x.md') and (R[2].Path = 'z.md'),
        'unscalable scores: the backend''s order');
  Check(Length(RankMemoryHits(H, False, Today, 0)) = 0, 'k=0: nothing');
end;

begin
  Today := EncodeDate(2026, 12, 2);
  TestNoteDates;
  TestRecency;
  TestJaccard;
  TestPool;
  TestNewerWins;
  TestEvergreenWins;
  TestDuplicatesDropped;
  TestMMRPrefersDistinct;
  TestNoiseDropped;
  TestKAndEdgeCases;
  WriteLn;
  if Failures = 0 then WriteLn('memory_rank_tests: OK')
  else begin WriteLn('memory_rank_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
