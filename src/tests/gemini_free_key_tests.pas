program gemini_free_key_tests;
(*
  The two things a free-tier Gemini key needs from the provider:

    - it can't do Google Search, which PasClaw turns on by default. A
      grounded request from such a key comes back 429 with no quota
      named -- where a real rate limit names its quota. That 429 has to
      read as "the key refused grounding" (and the same request without
      it may go through), and a real rate limit must not.
    - a rate limit says how long to wait, in RetryInfo.retryDelay:
      seconds for the per-minute limit, hours for the daily one.

  The bodies below are the ones Gemini returned to a free-tier key.
  The retry header helper every provider uses is covered too.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Providers.HTTP,
  PasClaw.Providers.Gemini;

var Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

const
  { What a grounded request from a free-tier key gets: no quota named. }
  NoGrounding =
    '{"error": {"code": 429, "message": "You exceeded your current quota, ' +
    'please check your plan and billing details. For more information on ' +
    'this error, head to: https://aistudio.google.com/docs/rate-limits.", ' +
    '"status": "RESOURCE_EXHAUSTED", "details": [{"@type": ' +
    '"type.googleapis.com/google.rpc.Help", "links": [{"description": ' +
    '"Learn more about Gemini API quotas", "url": ' +
    '"https://aistudio.google.com/docs/rate-limits"}]}]}}';

  { The daily cap: names its quota, asks for hours. }
  Daily =
    '{"error": {"code": 429, "message": "You exceeded your current quota. ' +
    'Please retry in 9h32m43.105917081s.", "status": "RESOURCE_EXHAUSTED", ' +
    '"details": [{"@type": "type.googleapis.com/google.rpc.QuotaFailure", ' +
    '"violations": [{"quotaMetric": ' +
    '"generativelanguage.googleapis.com/generate_content_free_tier_requests", ' +
    '"quotaId": "GenerateRequestsPerDayPerProjectPerModel-FreeTier", ' +
    '"quotaDimensions": {"location": "global", "model": "gemini-3.6-flash"}, ' +
    '"quotaValue": "20"}]}, {"@type": "type.googleapis.com/google.rpc.RetryInfo", ' +
    '"retryDelay": "34363s"}]}}';

  { The per-minute limit: names its quota, asks for seconds. }
  PerMinute =
    '{"error": {"code": 429, "message": "Please retry in 37.5s.", ' +
    '"status": "RESOURCE_EXHAUSTED", "details": [{"@type": ' +
    '"type.googleapis.com/google.rpc.QuotaFailure", "violations": [{' +
    '"quotaMetric": "generativelanguage.googleapis.com/generate_content_free_tier_requests", ' +
    '"quotaId": "GenerateRequestsPerMinutePerProjectPerModel-FreeTier"}]}, ' +
    '{"@type": "type.googleapis.com/google.rpc.RetryInfo", "retryDelay": "37.5s"}]}}';

  { A search quota of its own, should Gemini name one. }
  SearchQuota =
    '{"error": {"code": 429, "status": "RESOURCE_EXHAUSTED", "details": [{' +
    '"@type": "type.googleapis.com/google.rpc.QuotaFailure", "violations": [{' +
    '"quotaMetric": "generativelanguage.googleapis.com/search_grounding_requests", ' +
    '"quotaId": "SearchGroundingRequestsPerDay-FreeTier"}]}]}}';

procedure TestRetryDelay;
begin
  WriteLn('RetryInfo.retryDelay');
  Check(GeminiRetryDelayMs(PerMinute) = 37500, 'per-minute "37.5s" = 37500 ms (got ' +
        IntToStr(GeminiRetryDelayMs(PerMinute)) + ')');
  Check(GeminiRetryDelayMs(Daily) = 34363000, 'daily "34363s" = 34363000 ms (got ' +
        IntToStr(GeminiRetryDelayMs(Daily)) + ')');
  Check(GeminiRetryDelayMs(NoGrounding) = 0, 'no RetryInfo = 0');
  Check(GeminiRetryDelayMs('not json') = 0, 'a body that is not JSON = 0');
  Check(GeminiRetryDelayMs('') = 0, 'an empty body = 0');
end;

procedure TestRefusedGrounding;
begin
  WriteLn('which refusals mean "this key has no grounding"');
  Check(GeminiRefusedGrounding(429, NoGrounding), 'a 429 naming no quota: yes');
  Check(GeminiRefusedGrounding(429, SearchQuota), 'a 429 naming a search quota: yes');
  Check(not GeminiRefusedGrounding(429, Daily), 'the daily cap: no');
  Check(not GeminiRefusedGrounding(429, PerMinute), 'the per-minute limit: no');
  Check(GeminiRefusedGrounding(400,
        '{"error":{"code":400,"message":"Tool use with google_search is unsupported"}}'),
        'a 400 about google_search: yes');
  Check(GeminiRefusedGrounding(403,
        '{"error":{"code":403,"message":"Grounding with Google Search is not enabled"}}'),
        'a 403 about grounding: yes');
  Check(not GeminiRefusedGrounding(400,
        '{"error":{"code":400,"message":"Invalid JSON payload received"}}'),
        'a 400 about something else: no');
  Check(not GeminiRefusedGrounding(500, NoGrounding), 'a 500: no');
  Check(not GeminiRefusedGrounding(200, ''), 'a 200: no');
end;

procedure TestRetryAfterHeader;
var H: THeaderPairs;
begin
  WriteLn('Retry-After headers');
  SetLength(H, 0);
  Check(RetryAfterHeaderMs(H) = 0, 'no header = 0');
  SetLength(H, 1);
  H[0] := MakeHeader('Retry-After', '7');
  Check(RetryAfterHeaderMs(H) = 7000, 'Retry-After: 7 = 7000 ms');
  H[0] := MakeHeader('retry-after', '1.5');
  Check(RetryAfterHeaderMs(H) = 1500, 'retry-after: 1.5 = 1500 ms (name case ignored)');
  H[0] := MakeHeader('Retry-After', 'Wed, 21 Oct 2026 07:28:00 GMT');
  Check(RetryAfterHeaderMs(H) = 0, 'an HTTP date = 0 (own backoff applies)');
  SetLength(H, 2);
  H[0] := MakeHeader('Retry-After', '2');
  H[1] := MakeHeader('retry-after-ms', '250');
  Check(RetryAfterHeaderMs(H) = 250, 'retry-after-ms wins over Retry-After');
end;

begin
  TestRetryDelay;
  TestRefusedGrounding;
  TestRetryAfterHeader;
  WriteLn;
  if Failures = 0 then WriteLn('gemini_free_key_tests: OK')
  else begin WriteLn('gemini_free_key_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
