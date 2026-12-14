#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
[Setup]
AppId={{D28F5E9B-714A-46A8-9CC1-BC09A167AC72}
AppName=BCN POS
AppVersion={#AppVersion}
AppPublisher=BCN
DefaultDirName={autopf}\BCN POS
DefaultGroupName=BCN POS
DisableProgramGroupPage=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
OutputDir=..\dist
OutputBaseFilename=BCN_POS_Setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
SetupIconFile=..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\bcn_pos.exe
CloseApplications=yes
RestartApplications=no

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional shortcuts:"

[Files]
Source: "..\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\build\installer_deps\vc_redist.x64.exe"; DestDir: "{tmp}"; Flags: deleteafterinstall

[Icons]
Name: "{group}\BCN POS"; Filename: "{app}\bcn_pos.exe"; WorkingDir: "{app}"
Name: "{autodesktop}\BCN POS"; Filename: "{app}\bcn_pos.exe"; WorkingDir: "{app}"; Tasks: desktopicon

[Run]
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; StatusMsg: "Installing Microsoft Visual C++ Runtime..."; Flags: waituntilterminated; Check: NeedsVCRuntime
Filename: "{app}\bcn_pos.exe"; Description: "Launch BCN POS"; Flags: nowait postinstall skipifsilent runasoriginaluser

[Code]
function NeedsVCRuntime: Boolean;
var
  Installed: Cardinal;
begin
  Result := True;
  if RegQueryDWordValue(HKLM64, 'SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64', 'Installed', Installed) then
    Result := Installed <> 1;
end;
