#define AppName "Bloxawys"
#define AppExe "bloxawys.exe"
#ifndef SourceDir
  #define SourceDir AddBackslash(SourcePath) + "..\..\build\windows\x64\runner\Release"
#endif
#define AppBinary AddBackslash(SourceDir) + AppExe
#define AppVersion GetStringFileInfo(AppBinary, "ProductVersion")
#define FileVersion GetVersionNumbersString(AppBinary)

[Setup]
AppId={{bloxawys-packfoundry}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=Axawys
AppPublisherURL=https://github.com/Axawys/BloxAwys
AppSupportURL=https://github.com/Axawys/BloxAwys
AppUpdatesURL=https://github.com/Axawys/BloxAwys/releases
VersionInfoVersion={#FileVersion}
VersionInfoProductTextVersion={#AppVersion}
VersionInfoProductName={#AppName}
VersionInfoCompany=Axawys
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequiredOverridesAllowed=dialog
OutputDir=..\..\build\installer
OutputBaseFilename=bloxawys-setup
SetupIconFile=..\..\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExe}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
LanguageDetectionMethod=none
UsePreviousLanguage=no

[Languages]
Name: "russian"; MessagesFile: "compiler:Languages\Russian.isl"; LicenseFile: "license.ru.txt"
Name: "english"; MessagesFile: "compiler:Default.isl"; LicenseFile: "..\..\LICENSE"

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "..\..\LICENSE"; DestDir: "{app}"; Flags: ignoreversion
Source: "license.ru.txt"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent
