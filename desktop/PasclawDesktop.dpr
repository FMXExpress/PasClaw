program PasclawDesktop;

(*
  PasClaw Desktop -- the FireMonkey client.

  Everything this project compiles is inside the repository: the PasClaw
  units it shares with the CLI and with Studio (the client library, the
  voice conversation, computer use and its strip), and the retro window manager
  vendored under retro\ (MIT, from Cross-Platform-Retro-OS-Styles --
  see retro\README.md). It used to reach for the styles repo through a
  ..\..\ sibling path, which meant the project only opened on a machine
  that happened to have that checkout.

  The .style files are a runtime asset, not a build dependency; the
  desktop runs without them and FindStyleDir picks them up when present.
*)

uses
  System.StartUpCopy,
  FMX.Forms,
  uDesktopMain in 'uDesktopMain.pas' {FormMain},
  uDesktopGlyphs in 'uDesktopGlyphs.pas',
  PasClaw.Client.Api in '..\src\pkg\component\PasClaw.Client.Api.pas',
  PasClaw.Client.InputHistory in '..\src\pkg\component\PasClaw.Client.InputHistory.pas',
  PasClaw.Client.Suggest in '..\src\pkg\component\PasClaw.Client.Suggest.pas',
  PasClaw.JSON in '..\src\pkg\json\PasClaw.JSON.pas',
  PasClaw.Utils in '..\src\pkg\utils\PasClaw.Utils.pas',
  PasClaw.TTS.Windows in '..\src\pkg\providers\PasClaw.TTS.Windows.pas',
  PasClaw.Client.Summon in '..\src\pkg\component\PasClaw.Client.Summon.pas',
  PasClaw.Client.Voice in '..\src\pkg\component\PasClaw.Client.Voice.pas',
  PasClaw.Crypto.HMAC in '..\src\pkg\crypto\PasClaw.Crypto.HMAC.pas',
  PasClaw.Platform in '..\src\pkg\platform\PasClaw.Platform.pas',
  PasClaw.Platform.Screen in '..\src\pkg\platform\PasClaw.Platform.Screen.pas',
  PasClaw.ComputerUse.Overlay in '..\src\pkg\tools\PasClaw.ComputerUse.Overlay.pas',
  PasClaw.ComputerUse.Act in '..\src\pkg\tools\PasClaw.ComputerUse.Act.pas',
  PasClaw.Client.Computer in '..\src\pkg\component\PasClaw.Client.Computer.pas',
  PasClaw.Client.Overlay in '..\src\pkg\component\PasClaw.Client.Overlay.pas',
  PasClaw.Client.SettingsSchema in '..\src\pkg\component\PasClaw.Client.SettingsSchema.pas',
  PasClaw.Client.OverlaySettings in '..\src\pkg\component\PasClaw.Client.OverlaySettings.pas',
  PasClaw.Client.ComputerStrip in '..\src\pkg\component\PasClaw.Client.ComputerStrip.pas',
  PasClaw.Client.Desk in '..\src\pkg\component\PasClaw.Client.Desk.pas',
  FMX.RetroWindows in 'retro\FMX.RetroWindows.pas',
  FMX.RetroSkins in 'retro\FMX.RetroSkins.pas';

{$R *.res}

begin
  Application.Initialize;
  Application.CreateForm(TFormMain, FormMain);
  Application.Run;
end.
