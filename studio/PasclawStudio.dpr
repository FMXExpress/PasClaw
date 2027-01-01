program PasclawStudio;

uses
  System.StartUpCopy,
  FMX.Forms,
  FMX.Skia,
  MasterDetail in 'MasterDetail.pas' {MasterDetailForm},
  PasclawAccessibility in 'PasclawAccessibility.pas',
  PasclawAccessibilityMac in 'PasclawAccessibilityMac.pas',
  PasclawAccessibilityLinux in 'PasclawAccessibilityLinux.pas',
  PasclawText in 'PasclawText.pas',
  PasclawInline in 'PasclawInline.pas',
  PasclawRichText in 'PasclawRichText.pas',
  PasclawWorkflowEdit in 'PasclawWorkflowEdit.pas',
  PasclawSearchUpdate in 'PasclawSearchUpdate.pas',
  PasclawMcpForm in 'PasclawMcpForm.pas',
  PasclawPresets in 'PasclawPresets.pas',
  PasclawChatFiles in 'PasclawChatFiles.pas',
  PasclawProjects in 'PasclawProjects.pas',
  PasclawClipFiles in 'PasclawClipFiles.pas',
  PasClaw.Client.Attach in '..\src\pkg\component\PasClaw.Client.Attach.pas',
  PasClaw.Client.InputHistory in '..\src\pkg\component\PasClaw.Client.InputHistory.pas',
  PasClaw.Client.Suggest in '..\src\pkg\component\PasClaw.Client.Suggest.pas',
  PasclawTurns in 'PasclawTurns.pas',
  PasClaw.Utils in '..\src\pkg\utils\PasClaw.Utils.pas',
  PasClaw.TTS.Windows in '..\src\pkg\providers\PasClaw.TTS.Windows.pas',
  PasClaw.Client.Summon in '..\src\pkg\component\PasClaw.Client.Summon.pas',
  PasClaw.Client.Voice in '..\src\pkg\component\PasClaw.Client.Voice.pas',
  PasClaw.Client.VoiceLive in '..\src\pkg\component\PasClaw.Client.VoiceLive.pas',
  PasClaw.Client.VoiceLiveWire in '..\src\pkg\component\PasClaw.Client.VoiceLiveWire.pas',
  PasClaw.Client.SettingsSchema in '..\src\pkg\component\PasClaw.Client.SettingsSchema.pas',
  PasClaw.Client.SettingsLists in '..\src\pkg\component\PasClaw.Client.SettingsLists.pas',
  PasclawSettingsLists in 'PasclawSettingsLists.pas',
  PasClaw.JSON in '..\src\pkg\json\PasClaw.JSON.pas',
  PasClaw.Crypto.HMAC in '..\src\pkg\crypto\PasClaw.Crypto.HMAC.pas',
  PasClaw.Platform in '..\src\pkg\platform\PasClaw.Platform.pas',
  PasClaw.Platform.Screen in '..\src\pkg\platform\PasClaw.Platform.Screen.pas',
  PasClaw.ComputerUse.Overlay in '..\src\pkg\tools\PasClaw.ComputerUse.Overlay.pas',
  PasClaw.ComputerUse.Act in '..\src\pkg\tools\PasClaw.ComputerUse.Act.pas',
  PasClaw.Client.Api in '..\src\pkg\component\PasClaw.Client.Api.pas',
  PasClaw.Client.Computer in '..\src\pkg\component\PasClaw.Client.Computer.pas',
  PasClaw.Client.Overlay in '..\src\pkg\component\PasClaw.Client.Overlay.pas',
  PasClaw.Client.ComputerStrip in '..\src\pkg\component\PasClaw.Client.ComputerStrip.pas',
  PasClaw.Client.LocalModel in '..\src\pkg\component\PasClaw.Client.LocalModel.pas',
  PasClaw.Client.LocalModel.Host in '..\src\pkg\component\PasClaw.Client.LocalModel.Host.pas',
  PasClaw.Client.LocalModel.Files in '..\src\pkg\component\PasClaw.Client.LocalModel.Files.pas',
  PasClaw.Client.LocalModel.Worker in '..\src\pkg\component\PasClaw.Client.LocalModel.Worker.pas',
  PasClaw.Client.LocalModel.LlamaApi in '..\src\pkg\component\PasClaw.Client.LocalModel.LlamaApi.pas',
  PasClaw.Client.LocalModel.LlamaChat in '..\src\pkg\component\PasClaw.Client.LocalModel.LlamaChat.pas',
  PasClaw.Client.LocalModel.Llama in '..\src\pkg\component\PasClaw.Client.LocalModel.Llama.pas',
  PasclawComputer in 'PasclawComputer.pas',
  PasClaw.Client.Asks in '..\src\pkg\component\PasClaw.Client.Asks.pas',
  PasclawAskCards in 'PasclawAskCards.pas',
  PasclawMini in 'PasclawMini.pas';

{$R *.res}

begin
  GlobalUseSkia := True;
  Application.Initialize;
  Application.CreateForm(TMasterDetailForm, MasterDetailForm);
  { After CreateForm, not in the constructor: the MSAA hook subclasses the
    native window, and the handle does not exist until the form is built. }
  InstallAccessibility(MasterDetailForm);
  InstallMacAccessibility(MasterDetailForm);
  InstallLinuxAccessibility(MasterDetailForm);
  Application.Run;
end.
