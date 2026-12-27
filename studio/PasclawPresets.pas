unit PasclawPresets;
(*
  PasclawPresets - Studio's prompt presets, kept out of MasterDetail.pas so
  FPC can compile and test them (make test-studio-mcp-presets).

  A preset is a named system prompt, as in the web UI (pasclaw.presets.v1
  in the browser's localStorage: name -> text). The gateway keeps no
  presets, so Studio keeps its own, in its ini:

    [prompt_presets]        name=<the text, UTF-8, base64>
    [prompt_presets_parts]  name#2=<more of it>, name#3=..., for a long one

  Why the parts: Delphi's TIniFile.ReadString reads a value into a buffer
  of 2048 characters (GetPrivateProfileString), so a preset longer than
  about 1.5 KB came back cut, and decoded to a broken tail. A value is
  written in pieces of PRESET_CHUNK characters; an ini from before (one
  piece) reads the same.

  Names: the ini's keys, so they are compared without case (Windows'
  profile API and FPC's TIniFile both do), and some are not keys at all:
  an "=" ends a key, a line starting with ";" or "#" is a comment and one
  starting with "[" a section. PresetNameProblem says what is wrong with
  one; saving a name that differs from a saved one only in case replaces
  it, under the new spelling.

  Also here: base64 for both compilers (Delphi's TNetEncoding breaks its
  output into 76-character lines, which an ini value cannot hold), used
  for the presets and for the MCP tab's pictures.
*)

{$IFDEF FPC}{$MODE DELPHI}{$H+}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Classes, IniFiles{$ELSE}System.SysUtils, System.Classes,
  System.IniFiles{$ENDIF};

const
  PRESETS_SECTION = 'prompt_presets';
  PRESETS_PARTS_SECTION = 'prompt_presets_parts';
  PRESET_CHUNK = 1800;
  PRESET_NAME_MAX = 80;

type
  TPresetNames = array of string;

(* What is wrong with Name as a preset's name, '' when nothing. Name is
   taken as typed: the caller trims. *)
function PresetNameProblem(const Name: string): string;

(* The saved presets' names, sorted without case. *)
function PresetNames(const IniPath: string): TPresetNames;

(* The saved name that Name stands for (same letters, any case); '' when
   there is none. *)
function PresetFind(const IniPath, Name: string): string;

function PresetRead(const IniPath, Name: string; out Text: string): Boolean;

(* Saves Text under Name, replacing a preset of the same name in any case.
   Returns the problem ('' when saved); Replaced says one was there. *)
function PresetSave(const IniPath, Name, Text: string;
  out Replaced: Boolean): string;

(* Renames OldName to NewName, keeping its text. A rename that only
   changes case is a rename. Returns the problem, '' when done. *)
function PresetRename(const IniPath, OldName, NewName: string): string;

function PresetDelete(const IniPath, Name: string): Boolean;

(* The text of a preset as an ini value and back. Decode gives the value
   itself when it is not base64 (written by hand). *)
function PresetEncodeText(const Text: string): string;
function PresetDecodeText(const Value: string): string;

function Base64EncodeBytes(const B: TBytes): string;
function Base64DecodeText(const S: string; out B: TBytes): Boolean;
function Utf8BytesOf(const S: string): TBytes;
function StringOfUtf8(const B: TBytes): string;

implementation

const
  B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

function Base64EncodeBytes(const B: TBytes): string;
var
  i, n, v: Integer;
  SB: TStringBuilder;
begin
  SB := TStringBuilder.Create;
  try
    n := Length(B);
    i := 0;
    while i + 2 < n do
    begin
      v := (B[i] shl 16) or (B[i + 1] shl 8) or B[i + 2];
      SB.Append(B64[((v shr 18) and 63) + 1]);
      SB.Append(B64[((v shr 12) and 63) + 1]);
      SB.Append(B64[((v shr 6) and 63) + 1]);
      SB.Append(B64[(v and 63) + 1]);
      Inc(i, 3);
    end;
    if n - i = 1 then
    begin
      v := B[i] shl 16;
      SB.Append(B64[((v shr 18) and 63) + 1]);
      SB.Append(B64[((v shr 12) and 63) + 1]);
      SB.Append('==');
    end
    else if n - i = 2 then
    begin
      v := (B[i] shl 16) or (B[i + 1] shl 8);
      SB.Append(B64[((v shr 18) and 63) + 1]);
      SB.Append(B64[((v shr 12) and 63) + 1]);
      SB.Append(B64[((v shr 6) and 63) + 1]);
      SB.Append('=');
    end;
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function B64Val(C: Char): Integer;
begin
  if CharInSet(C, ['A'..'Z']) then
    Result := Ord(C) - Ord('A')
  else if CharInSet(C, ['a'..'z']) then
    Result := Ord(C) - Ord('a') + 26
  else if CharInSet(C, ['0'..'9']) then
    Result := Ord(C) - Ord('0') + 52
  else if (C = '+') or (C = '-') then
    Result := 62
  else if (C = '/') or (C = '_') then
    Result := 63
  else
    Result := -1;
end;

function Base64DecodeText(const S: string; out B: TBytes): Boolean;
(* Line breaks and spaces are skipped; padding is optional; anything else
   that is not base64 (either alphabet) fails. *)
var
  Acc, Bits, i, n, Pad, V: Integer;
  C: Char;
begin
  SetLength(B, (Length(S) * 3) div 4 + 3);
  n := 0;
  Acc := 0;
  Bits := 0;
  Pad := 0;
  Result := False;
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if CharInSet(C, [#9, #10, #13, ' ']) then
      Continue;
    if C = '=' then
    begin
      Inc(Pad);
      Continue;
    end;
    if Pad > 0 then
      Exit;   { data after the padding }
    V := B64Val(C);
    if V < 0 then
      Exit;
    Acc := ((Acc shl 6) or V) and $FFFFFF;
    Inc(Bits, 6);
    if Bits >= 8 then
    begin
      Dec(Bits, 8);
      B[n] := (Acc shr Bits) and $FF;
      Inc(n);
    end;
  end;
  if (Pad > 2) or (Bits >= 6) then
    Exit;   { a lone sixth of a byte is not base64 }
  SetLength(B, n);
  Result := True;
end;

function Utf8BytesOf(const S: string): TBytes;
begin
  Result := nil;
{$IFDEF FPC}
  SetLength(Result, Length(S));
  if Length(S) > 0 then
    Move(S[1], Result[0], Length(S));
{$ELSE}
  Result := TEncoding.UTF8.GetBytes(S);
{$ENDIF}
end;

function StringOfUtf8(const B: TBytes): string;
begin
{$IFDEF FPC}
  SetLength(Result, Length(B));
  if Length(B) > 0 then
    Move(B[0], Result[1], Length(B));
{$ELSE}
  Result := TEncoding.UTF8.GetString(B);
{$ENDIF}
end;

function PresetEncodeText(const Text: string): string;
begin
  Result := Base64EncodeBytes(Utf8BytesOf(Text));
end;

function PresetDecodeText(const Value: string): string;
var
  B: TBytes;
begin
  if Value = '' then
    Exit('');
  if Base64DecodeText(Value, B) then
    Result := StringOfUtf8(B)
  else
    Result := Value;
end;

function PresetNameProblem(const Name: string): string;
var
  i: Integer;
begin
  Result := '';
  if Name = '' then
    Exit('Give the preset a name.');
  if Trim(Name) <> Name then
    Exit('A name can''t start or end with a space.');
  if Length(Name) > PRESET_NAME_MAX then
    Exit(Format('A name has at most %d characters.', [PRESET_NAME_MAX]));
  for i := 1 to Length(Name) do
    if Ord(Name[i]) < 32 then
      Exit('A name is one line.')
    else if Name[i] = '=' then
      Exit('A name can''t hold "=".')
    else if Name[i] = '#' then
      { the parts are kept as name#2, name#3 }
      Exit('A name can''t hold "#".');
  if CharInSet(Name[1], [';', '[', '"', '''']) then
    Exit('A name can''t start with ' + Name[1] + '.');
  if CharInSet(Name[Length(Name)], ['"', '''']) then
    Exit('A name can''t end with ' + Name[Length(Name)] + '.');
end;

function PresetNames(const IniPath: string): TPresetNames;
var
  Ini: TIniFile;
  L: TStringList;
  i: Integer;
begin
  Result := nil;
  L := TStringList.Create;
  Ini := TIniFile.Create(IniPath);
  try
    Ini.ReadSection(PRESETS_SECTION, L);
    L.CaseSensitive := False;
    L.Sort;
    SetLength(Result, L.Count);
    for i := 0 to L.Count - 1 do
      Result[i] := L[i];
  finally
    Ini.Free;
    L.Free;
  end;
end;

function PresetFind(const IniPath, Name: string): string;
var
  i: Integer;
  Names: TPresetNames;
begin
  Result := '';
  if Name = '' then
    Exit;
  Names := PresetNames(IniPath);
  for i := 0 to High(Names) do
    if SameText(Names[i], Name) then
      Exit(Names[i]);
end;

procedure DeleteParts(Ini: TIniFile; const Name: string);
var
  K: Integer;
begin
  K := 2;
  while Ini.ValueExists(PRESETS_PARTS_SECTION, Name + '#' + IntToStr(K)) do
  begin
    Ini.DeleteKey(PRESETS_PARTS_SECTION, Name + '#' + IntToStr(K));
    Inc(K);
  end;
end;

function ReadValue(Ini: TIniFile; const Name: string): string;
var
  K: Integer;
  Key: string;
begin
  Result := Ini.ReadString(PRESETS_SECTION, Name, '');
  K := 2;
  repeat
    Key := Name + '#' + IntToStr(K);
    if not Ini.ValueExists(PRESETS_PARTS_SECTION, Key) then
      Break;
    Result := Result + Ini.ReadString(PRESETS_PARTS_SECTION, Key, '');
    Inc(K);
  until False;
end;

procedure WriteValue(Ini: TIniFile; const Name, Value: string);
var
  K, P: Integer;
begin
  Ini.WriteString(PRESETS_SECTION, Name, Copy(Value, 1, PRESET_CHUNK));
  P := PRESET_CHUNK + 1;
  K := 2;
  while P <= Length(Value) do
  begin
    Ini.WriteString(PRESETS_PARTS_SECTION, Name + '#' + IntToStr(K),
      Copy(Value, P, PRESET_CHUNK));
    Inc(P, PRESET_CHUNK);
    Inc(K);
  end;
end;

procedure RemovePreset(Ini: TIniFile; const Name: string);
begin
  Ini.DeleteKey(PRESETS_SECTION, Name);
  DeleteParts(Ini, Name);
end;

function PresetRead(const IniPath, Name: string; out Text: string): Boolean;
var
  Ini: TIniFile;
  Stored: string;
begin
  Text := '';
  Stored := PresetFind(IniPath, Name);
  if Stored = '' then
    Exit(False);
  Ini := TIniFile.Create(IniPath);
  try
    Text := PresetDecodeText(ReadValue(Ini, Stored));
  finally
    Ini.Free;
  end;
  Result := True;
end;

function PresetSave(const IniPath, Name, Text: string;
  out Replaced: Boolean): string;
var
  Ini: TIniFile;
  Old: string;
begin
  Replaced := False;
  Result := PresetNameProblem(Name);
  if Result <> '' then
    Exit;
  Old := PresetFind(IniPath, Name);
  Replaced := Old <> '';
  Ini := TIniFile.Create(IniPath);
  try
    { removed first: the profile API keeps a key's old spelling when only
      its value is written, and a shorter text must not keep old parts }
    if Old <> '' then
      RemovePreset(Ini, Old);
    WriteValue(Ini, Name, PresetEncodeText(Text));
  finally
    Ini.Free;
  end;
end;

function PresetRename(const IniPath, OldName, NewName: string): string;
var
  Clash: string;
  Ini: TIniFile;
  Old: string;
  Value: string;
begin
  Old := PresetFind(IniPath, OldName);
  if Old = '' then
    Exit('There is no preset named "' + OldName + '".');
  Result := PresetNameProblem(NewName);
  if Result <> '' then
    Exit;
  if Old = NewName then
    Exit('It is already called "' + NewName + '".');
  Clash := PresetFind(IniPath, NewName);
  if (Clash <> '') and not SameText(Clash, Old) then
    Exit('There is already a preset named "' + Clash + '".');
  Ini := TIniFile.Create(IniPath);
  try
    Value := ReadValue(Ini, Old);
    RemovePreset(Ini, Old);
    WriteValue(Ini, NewName, Value);
  finally
    Ini.Free;
  end;
end;

function PresetDelete(const IniPath, Name: string): Boolean;
var
  Ini: TIniFile;
  Old: string;
begin
  Old := PresetFind(IniPath, Name);
  if Old = '' then
    Exit(False);
  Ini := TIniFile.Create(IniPath);
  try
    RemovePreset(Ini, Old);
  finally
    Ini.Free;
  end;
  Result := True;
end;

end.
