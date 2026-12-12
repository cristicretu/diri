; Diri for Windows: a per-user install, no administrator. Each version goes in its own folder under
; versions\, because the daemon (and the agents it runs) may still be running from the previous one
; and Windows won't replace a running program. The update in the app runs this silently with
; /DiriWaitPID=<its pid> /DiriRelaunch=1 (src/updater_desktop.odin).
; Built by scripts/package_windows.ps1, which passes Version, NumericVersion, Payload and Output.
#ifndef Version
  #error Version is required
#endif
[Setup]
; Diri 1.0's identity and folder, so this replaces its Start menu entry and uninstaller.
AppId=com.dirijor.diri
AppName=Diri
AppVersion={#Version}
AppPublisher=Cristi Cretu
AppPublisherURL=https://github.com/cristicretu/diri
VersionInfoVersion={#NumericVersion}
VersionInfoProductVersion={#NumericVersion}
VersionInfoProductTextVersion={#Version}
VersionInfoProductName=Diri
DefaultDirName={localappdata}\Programs\Diri
DefaultGroupName=Diri
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
CloseApplications=no
RestartApplications=no
UninstallDisplayIcon={app}\versions\{#Version}\diri-odin.exe
UninstallDisplayName=Diri
OutputDir={#Output}
OutputBaseFilename=diri-{#Version}-windows-x86_64-setup
SetupIconFile={#SourcePath}\diri.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
[Files]
Source: "{#Payload}\*"; DestDir: "{app}\versions\{#Version}"; Flags: ignoreversion recursesubdirs createallsubdirs
[Icons]
Name: "{autoprograms}\Diri"; Filename: "{app}\versions\{#Version}\diri-odin.exe"
[Run]
Filename: "{app}\versions\{#Version}\diri-odin.exe"; Description: "Open Diri"; Flags: nowait postinstall skipifsilent
Filename: "{app}\versions\{#Version}\diri-odin.exe"; Flags: nowait; Check: RelaunchAfterUpdate
[Code]
function OpenProcess(Access: LongWord; Inherit: Boolean; Pid: LongWord): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(Handle: THandle; Milliseconds: LongWord): LongWord;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseHandle(Handle: THandle): Boolean;
  external 'CloseHandle@kernel32.dll stdcall';

// The app that started this update quits first; wait for it, a minute at most.
function InitializeSetup(): Boolean;
var Pid: Integer; Process: THandle;
begin
  Result := True;
  Pid := StrToIntDef(ExpandConstant('{param:DiriWaitPID|0}'), 0);
  if Pid <= 0 then exit;
  Process := OpenProcess($00100000, False, Pid); // SYNCHRONIZE
  if Process = 0 then exit;
  Result := WaitForSingleObject(Process, 60000) = 0;
  CloseHandle(Process);
end;

function RelaunchAfterUpdate(): Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:DiriRelaunch|0}') = '1');
end;

// Earlier versions go once nothing runs from them. A folder whose program is still running can't
// be renamed, so it stays until a later update finds it free.
procedure CurStepChanged(CurStep: TSetupStep);
var Found: TFindRec; Root, Gone: String;
begin
  if CurStep <> ssPostInstall then exit;
  Root := ExpandConstant('{app}\versions');
  if not FindFirst(Root + '\*', Found) then exit;
  try
    repeat
      if ((Found.Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0) and (Found.Name <> '.') and (Found.Name <> '..') and (Found.Name <> '{#Version}') then
      begin
        Gone := Root + '\.gone-' + Found.Name;
        if (Copy(Found.Name, 1, 6) = '.gone-') then Gone := Root + '\' + Found.Name
        else if not RenameFile(Root + '\' + Found.Name, Gone) then Gone := '';
        if Gone <> '' then DelTree(Gone, True, True, True);
      end;
    until not FindNext(Found);
  finally
    FindClose(Found);
  end;
end;
