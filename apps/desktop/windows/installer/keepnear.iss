; apps/desktop/windows/installer/keepnear.iss
; Keepnear-Setup.exe: installs (or updates in place) the Windows app.
; Built by CI (Inno Setup 6). Per user, no administrator needed.
; Keepnear itself runs it with /DIR=<its own folder> when one arrives from
; a paired PC; run by hand, it updates the folder of the last install.

#define AppVer GetEnv("LR_VERSION")
#if AppVer == ""
  #define AppVer "dev"
#endif

[Setup]
AppId={{6B1E3C2A-5D4F-4A8B-9C7E-1F2D3A4B5C6D}
AppName=Keepnear
AppVersion={#AppVer}
AppVerName=Keepnear {#AppVer}
AppPublisher=Keepnear
DefaultDirName={localappdata}\Programs\Keepnear
UsePreviousAppDir=yes
DisableDirPage=auto
DisableProgramGroupPage=yes
DisableWelcomePage=yes
PrivilegesRequired=lowest
OutputDir=..\..\build\installer
OutputBaseFilename=Keepnear-Setup
Compression=lzma2/max
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Keepnear and its helpers (ffmpeg, lr_pdf…) running from the folder are
; closed first.
CloseApplications=force
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no
UninstallDisplayIcon={app}\LocalRoll.exe
UninstallDisplayName=Keepnear
WizardStyle=modern

[InstallDelete]
; The old version's Flutter files go first (none left over from it).
Type: filesandordirs; Name: "{app}\data"

[Files]
Source: "..\..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{userdesktop}\LocalRoll"; Filename: "{app}\LocalRoll.exe"
Name: "{userprograms}\Keepnear"; Filename: "{app}\LocalRoll.exe"

[Run]
Filename: "{app}\LocalRoll.exe"; Description: "Keepnear"; Flags: nowait postinstall
