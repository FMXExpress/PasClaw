program uiping;

(* uiping -- how long a window's UI thread takes to answer.

   Sends WM_NULL to the first visible top-level window whose title contains
   the text given, every 50 ms for the seconds given, and times each answer
   with SendMessageTimeout. A window whose UI thread is free answers in well
   under a millisecond. One that is busy -- painting, building controls,
   waiting on a network call it made on that thread -- answers only when it
   gets back to its message loop, and that wait is what the person at the
   window feels as a freeze.

     uiping "PasClaw Studio" 30
     uiping "PasClaw Desktop" 60 board-churn

   Prints one line: the label, how many answers, the median, 95th and 99th
   percentiles and the longest wait, how many waits passed 100 and 250 ms,
   and the total time spent in waits over 50 ms (stalled_ms). Run it, do the
   thing that feels slow, and compare the line with the same thing done
   while the window sits idle.

   Builds with Delphi: dcc64 uiping.dpr. Windows only -- it measures
   Windows' own message loop, which Wine provides too, so it runs there
   against a Windows build of Studio or the desktop. *)

{$APPTYPE CONSOLE}

uses
  Winapi.Windows, Winapi.Messages, System.SysUtils;

var
  Needle: string;
  Found: HWND;

function EnumProc(Wnd: HWND; Param: LPARAM): BOOL; stdcall;
var
  Buf: array[0..511] of Char;
begin
  Result := True;
  if not IsWindowVisible(Wnd) then Exit;
  if GetWindowText(Wnd, Buf, Length(Buf)) <= 0 then Exit;
  if Pos(Needle, string(Buf)) > 0 then
  begin
    Found := Wnd;
    Result := False;   { the first one is the one }
  end;
end;

procedure SortMs(var A: array of Double; N: Integer);
var
  Gap, I, J: Integer;
  V: Double;
begin
  { Shell sort: a few thousand values, no library needed. }
  Gap := N div 2;
  while Gap > 0 do
  begin
    for I := Gap to N - 1 do
    begin
      V := A[I];
      J := I;
      while (J >= Gap) and (A[J - Gap] > V) do
      begin
        A[J] := A[J - Gap];
        Dec(J, Gap);
      end;
      A[J] := V;
    end;
    Gap := Gap div 2;
  end;
end;

function At(const A: array of Double; N: Integer; Q: Double): Double;
var
  I: Integer;
begin
  I := Trunc(N * Q);
  if I > N - 1 then I := N - 1;
  Result := A[I];
end;

var
  Secs: Double;
  Label_: string;
  Freq, T0, T1, Start: Int64;
  Ms: array of Double;
  N, Lost, Over100, Over250, I, Tries: Integer;
  Dt, Stalled: Double;
  Res: DWORD_PTR;
  FS: TFormatSettings;
begin
  if ParamCount < 1 then
  begin
    Writeln('usage: uiping "window title text" [seconds=30] [label]');
    Halt(2);
  end;
  Needle := ParamStr(1);
  Secs := 30;
  if ParamCount >= 2 then Secs := StrToFloatDef(ParamStr(2), 30);
  Label_ := '';
  if ParamCount >= 3 then Label_ := ParamStr(3) + ' ';

  { The window may still be opening: look for up to 20 seconds. }
  Found := 0;
  Tries := 0;
  while (Found = 0) and (Tries < 200) do
  begin
    EnumWindows(@EnumProc, 0);
    if Found = 0 then
    begin
      Sleep(100);
      Inc(Tries);
    end;
  end;
  if Found = 0 then
  begin
    Writeln('no visible window has "', Needle, '" in its title');
    Halt(1);
  end;

  QueryPerformanceFrequency(Freq);
  QueryPerformanceCounter(Start);
  SetLength(Ms, 1024);
  N := 0;
  Lost := 0;
  repeat
    QueryPerformanceCounter(T0);
    Res := 0;
    if SendMessageTimeout(Found, WM_NULL, 0, 0, SMTO_NORMAL, 10000, @Res) = 0 then
    begin
      { gone, or ten seconds without an answer }
      Inc(Lost);
      if not IsWindow(Found) then Break;
    end
    else
    begin
      QueryPerformanceCounter(T1);
      Dt := (T1 - T0) * 1000.0 / Freq;
      if N > High(Ms) then SetLength(Ms, Length(Ms) * 2);
      Ms[N] := Dt;
      Inc(N);
      if Dt < 50 then Sleep(Trunc(50 - Dt));
    end;
    QueryPerformanceCounter(T1);
  until (T1 - Start) / Freq >= Secs;

  if N = 0 then
  begin
    Writeln(Label_, 'no answers, lost=', Lost);
    Halt(1);
  end;
  SortMs(Ms, N);
  Over100 := 0;
  Over250 := 0;
  Stalled := 0;
  for I := 0 to N - 1 do
  begin
    if Ms[I] > 50 then Stalled := Stalled + Ms[I];
    if Ms[I] > 100 then Inc(Over100);
    if Ms[I] > 250 then Inc(Over250);
  end;
  FS := TFormatSettings.Create;
  FS.DecimalSeparator := '.';
  Writeln(Format('%spings=%d lost=%d p50=%.1fms p95=%.1fms p99=%.1fms ' +
    'max=%.1fms over100=%d over250=%d stalled_ms=%.0f',
    [Label_, N, Lost, At(Ms, N, 0.5), At(Ms, N, 0.95), At(Ms, N, 0.99),
     Ms[N - 1], Over100, Over250, Stalled], FS));
end.
