program client_asks_tests;
(*
  PasClaw.Client.Asks: the questions a tool call puts to the person, as a
  client keeps and draws them (Studio's cards; the web UI's askCardHTML,
  renderRunAsks, jobAskAdd / jobAskGone / jobAskSync). Pinned here:

    - the stream's comments: `: pasclaw-ask` and `: pasclaw-ask-resolved`
      found in pieces cut anywhere, other comments and data lines left;
    - the feed's events: permission_request's ask, permission_resolved's
      id and answer, nothing from anything else;
    - a turn's question: added once, decided by the stream (here, or
      elsewhere), "nobody" when unanswered, taken back when the turn
      stopped, cleared by the next turn of that chat only;
    - an answer from here: once only; 200 decides it, 404 leaves it to the
      stream, a failure to send lets it be answered again with the reason;
    - a job's question: only one in a job's name is taken; resolved on the
      feed or answered here, it goes; a resync brings back what was missed,
      drops what is no longer pending, keeps what came after the list was
      asked for, and does not bring back what was resolved since;
    - the card: the web's words and buttons, the action, a cut resource,
      a workflow's steps, and the job's line;
    - the request: which one carries X-PasClaw-Asks, the path and body of
      an answer.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Client.Asks;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('  FAIL: ', Msg);
    Inc(Failures);
  end;
end;

function AskJ(const Id, Tool, Job: string): string;
begin
  Result := '{"id":"' + Id + '","session":"s1","tool":"' + Tool +
    '","resource":"/ws/a.txt","args":"{\"path\":\"a.txt\"}","reason":"rule says ask",' +
    '"job":"' + Job + '","action":"write_file\n  path: a.txt"}';
end;

function StateOf(B: TAskBoard; const Id: string): TAskState;
var
  A: TAskItem;
begin
  if B.Find(Id, A) then
    Result := A.State
  else
    Result := akGone;   { only asked of ids that are there }
end;

procedure TestScan;
var
  Pending: string;
  Asks, Res: TStringList;
  Whole: string;
  I: Integer;
begin
  Asks := TStringList.Create;
  Res := TStringList.Create;
  try
    Whole := ': connected'#10 +
      'data: {"choices":[{"delta":{"content":"hi"}}]}'#10#10 +
      ': pasclaw-tool {"t":"call","name":"write_file"}'#10 +
      ': pasclaw-ask ' + AskJ('ask-1', 'write_file', '') + #10 +
      ': pasclaw-ask-resolved {"id":"ask-1","answer":"allow"}'#13#10 +
      ': pasclaw-askew {"id":"no"}'#10 +
      'data: [DONE]'#10;
    { every cut point gives the same result }
    for I := 1 to Length(Whole) - 1 do
    begin
      Asks.Clear;
      Res.Clear;
      Pending := '';
      AskScanChunk(Pending, Copy(Whole, 1, I), Asks, Res);
      AskScanChunk(Pending, Copy(Whole, I + 1, MaxInt), Asks, Res);
      if (Asks.Count <> 1) or (Res.Count <> 1) then
      begin
        Check(False, Format('scan cut at %d: %d asks, %d resolved', [I, Asks.Count, Res.Count]));
        Break;
      end;
    end;
    Check((Asks.Count = 1) and (Pos('"id":"ask-1"', Asks[0]) > 0) and (Copy(Asks[0], 1, 1) = '{'),
      'the ask comment''s JSON: ' + Asks.Text);
    Check((Res.Count = 1) and (Res[0] = '{"id":"ask-1","answer":"allow"}'),
      'the resolved comment''s JSON: ' + Res.Text);
    { a line not ended yet waits }
    Asks.Clear;
    Pending := '';
    AskScanChunk(Pending, ': pasclaw-ask {"id":"x"}', Asks, nil);
    Check((Asks.Count = 0) and (Pending <> ''), 'an unended line was taken');
    AskScanChunk(Pending, #10, Asks, nil);
    Check(Asks.Count = 1, 'the line, ended, was not taken');
  finally
    Asks.Free;
    Res.Free;
  end;
end;

procedure TestFeedFrame;
var
  A: TAskItem;
  K: TAskFeedKind;
  J, Id, Ans: string;
begin
  K := AskFeedFrame('{"type":"permission_request","seq":4,"ask":' + AskJ('ask-9', 'stand__danger', 'bg-3') + '}',
    J, Id, Ans);
  Check((K = afRequest) and (Id = 'ask-9') and ParseAsk(J, A) and (A.Job = 'bg-3') and
    (A.Tool = 'stand__danger'), 'permission_request: ' + J);
  K := AskFeedFrame('{"type":"permission_resolved","id":"ask-9","answer":"nobody"}', J, Id, Ans);
  Check((K = afResolved) and (Id = 'ask-9') and (Ans = 'nobody'), 'permission_resolved');
  K := AskFeedFrame('{"type":"job","id":"ask-9"}', J, Id, Ans);
  Check(K = afNone, 'another event taken for a question');
  K := AskFeedFrame('not json', J, Id, Ans);
  Check(K = afNone, 'garbage taken for a question');
  K := AskFeedFrame('{"type":"permission_request"}', J, Id, Ans);
  Check(K = afNone, 'a request with no ask');
end;

procedure TestTurnAsks;
var
  B: TAskBoard;
  A: TAskItem;
  V: Integer;
begin
  B := TAskBoard.Create;
  try
    Check(B.AddTurnAsk('chat-1', AskJ('ask-1', 'write_file', '')), 'a turn''s ask not added');
    Check(not B.AddTurnAsk('chat-1', AskJ('ask-1', 'write_file', '')), 'the same ask added twice');
    Check(not B.AddTurnAsk('chat-1', '{"tool":"x"}'), 'an ask with no id added');
    Check(B.OpenCount('chat-1') = 1, 'open count');
    Check(Length(B.TurnAsks('chat-1')) = 1, 'the chat''s asks');
    Check(Length(B.TurnAsks('chat-2')) = 0, 'another chat''s asks');
    Check(Length(B.JobAsks) = 0, 'a turn''s ask among the jobs''');
    { answered here, the stream confirms }
    V := B.Version;
    Check(B.BeginAnswer('ask-1'), 'cannot answer');
    Check(B.Version <> V, 'no change on answering');
    Check(not B.BeginAnswer('ask-1'), 'answered twice');
    Check(StateOf(B, 'ask-1') = akSending, 'not sending');
    B.AnswerDone('ask-1', acSession, 200, '');
    B.Find('ask-1', A);
    Check((A.State = akAnswered) and (A.Answer = 'session') and A.ByUs, 'answered here');
    Check(AskOutcomeText(A) = 'Allowed for this chat', 'outcome: ' + AskOutcomeText(A));
    B.TurnResolved('{"id":"ask-1","answer":"session"}');
    B.Find('ask-1', A);
    Check(A.ByUs and (AskOutcomeText(A) = 'Allowed for this chat'), 'the stream''s confirm lost "here"');
    Check(B.OpenCount('chat-1') = 0, 'still open once answered');
    { answered elsewhere: the stream says so }
    B.AddTurnAsk('chat-1', AskJ('ask-2', 'write_file', ''));
    B.TurnResolved('{"id":"ask-2","answer":"deny"}');
    B.Find('ask-2', A);
    Check((A.State = akAnswered) and not A.ByUs and (AskOutcomeText(A) = 'Denied (answered elsewhere)'),
      'answered elsewhere: ' + AskOutcomeText(A));
    Check(not B.BeginAnswer('ask-2'), 'a decided ask answered');
    { too late from here (404), then the stream says who }
    B.AddTurnAsk('chat-1', AskJ('ask-3', 'write_file', ''));
    B.BeginAnswer('ask-3');
    B.AnswerDone('ask-3', acAllow, 404, '');
    Check(StateOf(B, 'ask-3') = akGone, 'a 404 is not "gone"');
    B.FeedResolved('ask-3', 'allow');
    B.Find('ask-3', A);
    Check((A.State = akAnswered) and not A.ByUs, 'after a 404 the decision is someone else''s');
    { unanswered in time }
    B.AddTurnAsk('chat-1', AskJ('ask-4', 'write_file', ''));
    B.TurnResolved('{"id":"ask-4","answer":"nobody"}');
    B.Find('ask-4', A);
    Check((A.State = akNobody) and (AskOutcomeText(A) = 'No answer - not allowed'), 'nobody');
    { a failure to send: answerable again, with why }
    B.AddTurnAsk('chat-1', AskJ('ask-5', 'write_file', ''));
    B.BeginAnswer('ask-5');
    B.AnswerDone('ask-5', acAllow, 0, 'connection refused');
    B.Find('ask-5', A);
    Check((A.State = akPending) and (Pos('connection refused', A.Note) > 0), 'a failed send: ' + A.Note);
    Check(B.BeginAnswer('ask-5'), 'a failed send cannot be tried again');
    B.AnswerDone('ask-5', acDeny, 500, '');
    B.Find('ask-5', A);
    Check((A.State = akPending) and (Pos('500', A.Note) > 0), 'a 500: ' + A.Note);
    { the turn stopped with it open: taken back, and the gateway's "nobody" keeps that }
    B.TurnEnded('chat-1', True);
    B.Find('ask-5', A);
    Check((A.State = akWithdrawn) and (AskOutcomeText(A) <> '') and not AskAnswerable(A), 'stopped: ' + AskOutcomeText(A));
    B.FeedResolved('ask-5', 'nobody');
    Check(StateOf(B, 'ask-5') = akWithdrawn, 'a taken-back ask turned into nobody''s');
    Check(StateOf(B, 'ask-1') = akAnswered, 'the stop touched a decided ask');
    { another chat's turn is not touched by this one's }
    B.AddTurnAsk('chat-2', AskJ('ask-6', 'write_file', ''));
    B.TurnEnded('chat-1', False);
    Check(StateOf(B, 'ask-6') = akPending, 'another chat''s ask taken back');
    B.ClearRun('chat-1');
    Check((Length(B.TurnAsks('chat-1')) = 0) and (Length(B.TurnAsks('chat-2')) = 1),
      'the next turn cleared the wrong chat''s');
  finally
    B.Free;
  end;
end;

procedure TestJobAsks;
var
  B: TAskBoard;
  Stamp: Integer;
  A: TAskItem;
begin
  B := TAskBoard.Create;
  try
    Check(not B.AddJobAsk(AskJ('ask-1', 'write_file', '')), 'a turn''s ask taken from the feed');
    Check(B.AddJobAsk(AskJ('ask-2', 'stand__danger', 'bg-1')), 'a job''s ask not taken');
    Check(not B.AddJobAsk(AskJ('ask-2', 'stand__danger', 'bg-1')), 'a job''s ask taken twice');
    Check((Length(B.JobAsks) = 1) and (Length(B.JobAsks('bg-1')) = 1) and (Length(B.JobAsks('bg-2')) = 0),
      'the job''s asks');
    Check(Length(B.TurnAsks('')) = 0, 'a job''s ask among a turn''s');
    { resolved on the feed: it goes, and the feed's late copy does not bring it back }
    B.FeedResolved('ask-2', 'nobody');
    Check(B.IndexOf('ask-2') < 0, 'resolved on the feed, still shown');
    Check(not B.AddJobAsk(AskJ('ask-2', 'stand__danger', 'bg-1')), 'a resolved ask came back');
    { answered here: it goes }
    B.AddJobAsk(AskJ('ask-3', 'stand__danger', 'bg-1'));
    B.BeginAnswer('ask-3');
    B.AnswerDone('ask-3', acAllow, 200, '');
    Check(B.IndexOf('ask-3') < 0, 'answered here, still shown');
    { already answered or taken back elsewhere (404): it goes }
    B.AddJobAsk(AskJ('ask-4', 'stand__danger', 'bg-1'));
    B.BeginAnswer('ask-4');
    B.AnswerDone('ask-4', acAllow, 404, '');
    Check(B.IndexOf('ask-4') < 0, 'a 404, still shown');
    { not sent: it stays, answerable }
    B.AddJobAsk(AskJ('ask-5', 'stand__danger', 'bg-1'));
    B.BeginAnswer('ask-5');
    B.AnswerDone('ask-5', acAllow, 0, 'timed out');
    B.Find('ask-5', A);
    Check((A.State = akPending) and (A.Note <> ''), 'a failed send of a job''s answer');

    { a resync: ask-5 no longer pending, ask-7 missed, ask-1 (a turn's) not taken }
    Stamp := B.ResyncStamp;
    { the feed meanwhile: ask-8 came after the list was asked for, ask-9 resolved }
    B.AddJobAsk(AskJ('ask-8', 'stand__danger', 'bg-2'));
    B.FeedResolved('ask-9', 'deny');
    Check(B.Resync('{"pending":[' + AskJ('ask-7', 'stand__danger', 'bg-2') + ',' +
      AskJ('ask-1', 'write_file', '') + ',' + AskJ('ask-9', 'stand__danger', 'bg-2') + ']}', Stamp),
      'resync refused the list');
    Check(B.IndexOf('ask-5') < 0, 'resync kept an ask no longer pending');
    Check(B.IndexOf('ask-7') >= 0, 'resync did not bring back a missed ask');
    Check(B.IndexOf('ask-1') < 0, 'resync took a turn''s ask');
    Check(B.IndexOf('ask-8') >= 0, 'resync dropped an ask that came after the list was asked for');
    Check(B.IndexOf('ask-9') < 0, 'resync brought back an ask resolved since');
    Check(not B.Resync('{"error":"x"}', B.ResyncStamp), 'resync took an error for the list');
    Check(B.IndexOf('ask-7') >= 0, 'a failed resync dropped asks');
    { the next resync, ask-8 now listed nowhere: it goes }
    Check(B.Resync('{"pending":[' + AskJ('ask-7', 'stand__danger', 'bg-2') + ']}', B.ResyncStamp), 'resync 2');
    Check((B.IndexOf('ask-8') < 0) and (B.IndexOf('ask-7') >= 0), 'the second resync');
    { a turn's ask survives a resync }
    B.AddTurnAsk('c', AskJ('ask-20', 'write_file', ''));
    B.Resync('{"pending":[]}', B.ResyncStamp);
    Check((B.IndexOf('ask-20') >= 0) and (B.IndexOf('ask-7') < 0), 'a resync touched a turn''s ask');
  finally
    B.Free;
  end;
end;

procedure TestCard;
var
  A: TAskItem;
  T: TAskCardText;
  Long: string;
begin
  ParseAsk(AskJ('ask-1', 'write_file', ''), A);
  T := AskCardText(A, '');
  Check(T.Title = 'Allow write_file on /ws/a.txt?', 'title: ' + T.Title);
  Check(T.Why = 'rule says ask', 'why');
  Check(T.Lines = 'write_file'#10'  path: a.txt', 'the action: ' + T.Lines);
  Check((T.Buttons[acAllow] = 'Allow once') and (T.Buttons[acSession] = 'Allow for this chat') and
    (T.Buttons[acDeny] = 'Deny'), 'buttons');
  Check((T.From = '') and (T.Outcome = '') and not T.Workflow, 'a turn''s card');
  { an older gateway: no action, the arguments }
  A.Action := '';
  T := AskCardText(A, '');
  Check(T.Lines = 'write_file' + sLineBreak + '  {"path":"a.txt"}', 'no action: ' + T.Lines);
  { a long resource is cut }
  Long := StringOfChar('x', 200);
  A.Resource := Long;
  T := AskCardText(A, '');
  Check(T.Title = 'Allow write_file on ' + StringOfChar('x', 157) + '...?', 'cut: ' + T.Title);
  A.Resource := '';
  T := AskCardText(A, '');
  Check(T.Title = 'Allow write_file?', 'no resource: ' + T.Title);
  { a job's line }
  ParseAsk(AskJ('ask-2', 'stand__danger', 'bg-1'), A);
  T := AskCardText(A, 'My chat');
  Check(T.From = 'A script running in the background (job bg-1, from My chat) wants to use a tool. No answer means no.',
    'job line: ' + T.From);
  T := AskCardText(A, '');
  Check(T.From = 'A script running in the background (job bg-1) wants to use a tool. No answer means no.',
    'job line, no chat: ' + T.From);
  { decided: the outcome, no buttons }
  A.State := akAnswered;
  A.Answer := 'allow';
  A.ByUs := True;
  T := AskCardText(A, '');
  Check(T.Outcome = 'Allowed once', 'outcome on the card');
  { a workflow save lists its steps }
  ParseAsk('{"id":"ask-w","tool":"workflow_save","resource":"daily",' +
    '"args":"{\"name\":\"Daily\",\"description\":\"Every morning\",\"inputs\":[{\"name\":\"day\"}],' +
    '\"nodes\":[{\"id\":\"a\",\"tool\":\"read_file\",\"args\":{\"path\":\"x\"}},{\"id\":\"b\",\"tool\":\"write_file\"}]}"}', A);
  T := AskCardText(A, '');
  Check(T.Workflow and (T.Title = 'Save the workflow Daily as a tool?'), 'workflow title: ' + T.Title);
  Check(T.Why = 'Every morning' + sLineBreak + 'Inputs: day', 'workflow why: ' + T.Why);
  Check((Pos('1. a - read_file {"path":"x"}', T.Lines) = 1) and (Pos('2. b - write_file {}', T.Lines) > 0),
    'workflow steps: ' + T.Lines);
  Check(T.Footer = 'Once saved it runs, and agents can call it as wf_daily.', 'footer: ' + T.Footer);
  Check((T.Buttons[acAllow] = 'Save') and (T.Buttons[acDeny] = 'Don''t save'), 'workflow buttons');
  { a workflow_save with no steps is an ordinary card }
  ParseAsk('{"id":"ask-w2","tool":"workflow_save","resource":"r","args":"{\"name\":\"x\"}"}', A);
  T := AskCardText(A, '');
  Check(not T.Workflow and (T.Buttons[acAllow] = 'Allow once'), 'a stepless workflow_save');
end;

procedure TestRequest;
begin
  Check(AskWantsInline('POST', '/v1/chat/completions'), 'the chat turn does not ask inline');
  Check(AskWantsInline('post', '/v1/chat/completions?x=1'), 'with a query');
  Check(not AskWantsInline('GET', '/v1/chat/completions'), 'a GET asks inline');
  Check(not AskWantsInline('POST', '/v1/sessions'), 'another route asks inline');
  Check(AskAnswerPath('ask-0A1B2C-7') = '/v1/permissions/ask-0A1B2C-7', 'path');
  Check(AskAnswerPath('a b/c') = '/v1/permissions/a%20b%2Fc', 'path escaping: ' + AskAnswerPath('a b/c'));
  Check(AskAnswerBody(acAllow) = '{"answer":"allow"}', 'allow body');
  Check(AskAnswerBody(acSession) = '{"answer":"session"}', 'session body');
  Check(AskAnswerBody(acDeny) = '{"answer":"deny"}', 'deny body');
  Check((AskInlineHeader = 'X-PasClaw-Asks') and (AskInlineValue = 'inline'), 'the header');
end;

begin
  TestScan;
  TestFeedFrame;
  TestTurnAsks;
  TestJobAsks;
  TestCard;
  TestRequest;
  if Failures > 0 then
  begin
    WriteLn(Format('client-asks: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('  ok: client asks: stream and feed parsing, turn and job questions, answers, resync, the card''s words');
end.
