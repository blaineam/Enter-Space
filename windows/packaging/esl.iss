; Enter Space Light — Windows installer (Inno Setup 6+).
;
; Per-user install: no administrator rights. Drives use the Cloud Files API
; built into Windows, so there is no driver to install.
;
; Built by .github/workflows/release.yml:
;   iscc /DAppVersion=1.2.3 /DArch=amd64 /DSrc=<dir with exes> esl.iss

#ifndef AppVersion
  #define AppVersion "0.0.0"
#endif
#ifndef Arch
  #define Arch "amd64"
#endif
#ifndef Src
  #define Src "..\..\dist\esl-" + AppVersion + "-windows-" + Arch
#endif

[Setup]
AppId={{6B0E3C1E-5E8B-4F2B-9A64-0E5C7A1E5A11}
AppName=Enter Space Light
AppVersion={#AppVersion}
AppVerName=Enter Space Light {#AppVersion}
AppPublisher=Blaine Miller
AppPublisherURL=https://wemiller.com/apps/enter-space/
AppSupportURL=https://github.com/blaineam/enter-space/issues
DefaultDirName={localappdata}\Programs\Enter Space Light
DefaultGroupName=Enter Space Light
DisableProgramGroupPage=yes
; The Cloud Files API arrived in Windows 10 version 1709.
MinVersion=10.0.16299
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
OutputBaseFilename=EnterSpaceLight-{#AppVersion}-windows-{#Arch}-setup
SetupIconFile=..\..\go\assets\app.ico
UninstallDisplayIcon={app}\EnterSpaceLight.exe
LicenseFile=..\..\LICENSE
InfoBeforeFile=..\..\go\NOTICE
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
#if Arch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif

[Files]
Source: "{#Src}\esl.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#Src}\EnterSpaceLight.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\..\go\NOTICE"; DestDir: "{app}"; DestName: "NOTICE.txt"; Flags: ignoreversion
Source: "..\..\go\THIRD_PARTY_NOTICES.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
; The AppUserModelID lets Windows show sync-failure notifications.
Name: "{group}\Enter Space Light"; Filename: "{app}\EnterSpaceLight.exe"; Parameters: "open"; AppUserModelID: "EnterSpaceLight"

[Run]
Filename: "{app}\EnterSpaceLight.exe"; Parameters: "run --open"; Description: "Start Enter Space Light"; Flags: nowait postinstall skipifsilent

[UninstallRun]
Filename: "{app}\esl.exe"; Parameters: "quit"; Flags: runhidden waituntilterminated; RunOnceId: "Quit"
; Placeholders are useless without the app; files never uploaded are kept.
Filename: "{app}\esl.exe"; Parameters: "remove-drive-folders"; Flags: runhidden waituntilterminated; RunOnceId: "DriveFolders"
Filename: "{app}\esl.exe"; Parameters: "autostart off"; Flags: runhidden waituntilterminated; RunOnceId: "Autostart"

[Code]
// Stop a running copy before files are replaced on upgrade.
function PrepareToInstall(var NeedsRestart: Boolean): String;
var
  Code: Integer;
begin
  if FileExists(ExpandConstant('{app}\esl.exe')) then
    Exec(ExpandConstant('{app}\esl.exe'), 'quit', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Result := '';
end;
