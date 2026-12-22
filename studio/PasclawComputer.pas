unit PasclawComputer;
(*
  "Let PasClaw use this computer", in Studio.

  The strip, the question (Allow once / Allow for this chat / Deny) and
  Esc Esc are PasClaw.Client.ComputerStrip, which the FMX Desktop uses
  too: one strip, one set of rules, whichever client offers the computer.
  This unit keeps the name Studio has always called it by.
*)

interface

uses
  PasClaw.Client.ComputerStrip;

type
  TStudioComputer = class(TClientComputer)
  public
    constructor Create;
  end;

implementation

constructor TStudioComputer.Create;
begin
  inherited Create('Studio');
end;

end.
