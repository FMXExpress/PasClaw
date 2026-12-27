unit PasclawClipFiles;
(*
  PasclawClipFiles - the files on the clipboard, for Studio's paste.

  FMX's clipboard service knows text and pictures, not the file list that
  Explorer's Copy puts there (CF_HDROP). Pasting files into the composer,
  as the web's chat takes them, reads that list here: Windows only; on
  other systems no files, and a paste is the clipboard's text or picture.
*)

interface

{ The full paths of the files on the clipboard, none when it holds none. }
function ClipboardFileNames: TArray<string>;

implementation

{$IFDEF MSWINDOWS}
uses
  Winapi.Windows, Winapi.ShellAPI;

function ClipboardFileNames: TArray<string>;
var
  H: HDROP;
  I, N, Len: UINT;
  Name: string;
begin
  SetLength(Result, 0);
  if not IsClipboardFormatAvailable(CF_HDROP) then
    Exit;
  if not OpenClipboard(0) then
    Exit;
  try
    H := HDROP(GetClipboardData(CF_HDROP));
    if H = 0 then
      Exit;
    N := DragQueryFile(H, $FFFFFFFF, nil, 0);
    if N = 0 then
      Exit;
    SetLength(Result, N);
    for I := 0 to N - 1 do
    begin
      Len := DragQueryFile(H, I, nil, 0);
      SetLength(Name, Len);
      if Len > 0 then
        DragQueryFile(H, I, PChar(Name), Len + 1);
      Result[I] := Name;
    end;
  finally
    CloseClipboard;
  end;
end;
{$ELSE}
function ClipboardFileNames: TArray<string>;
begin
  SetLength(Result, 0);
end;
{$ENDIF}

end.
