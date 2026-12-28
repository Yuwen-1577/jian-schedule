; 简课表 V3 Windows 安装包脚本 (Inno Setup 6)
; 用法：先执行 `flutter build windows --release`，再运行：
;   iscc /DAppVersion=3.0.0 windows\installer\simple_schedule.iss
; 或直接运行 `pwsh -File tools/package_windows.ps1`

#ifndef AppVersion
  #define AppVersion "3.4.0"
#endif

#ifndef BuildDir
  #define BuildDir "..\..\build\windows\x64\runner\Release"
#endif

#define AppName "简课表"
#define AppPublisher "Yuwen-1577"
#define AppURL "https://github.com/Yuwen-1577/jian-schedule"
#define AppExeName "class_schedule.exe"

[Setup]
AppId={{8C5A2C6F-7F57-4B83-A19E-2E51E8E4F3D1}
AppName={#AppName}
AppVersion={#AppVersion}
AppVerName={#AppName} {#AppVersion}
AppPublisher={#AppPublisher}
AppPublisherURL={#AppURL}
AppSupportURL={#AppURL}/issues
DefaultDirName={localappdata}\SimpleSchedule
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=..\..\build\windows\installer
OutputBaseFilename=SimpleSchedule-{#AppVersion}-windows-x64-setup
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\{#AppExeName}
Compression=lzma2/ultra64
SolidCompression=yes
WizardStyle=modern
AppMutex=Local\SimpleScheduleSingleInstanceMutex
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Default.isl"

[Messages]
SetupAppTitle=安装 — {#AppName}
SetupWindowTitle=安装 — {#AppName} {#AppVersion}
UninstallAppTitle=卸载 — {#AppName}
UninstallAppFullTitle=卸载 {#AppName}
ButtonBack=< 上一步(&B)
ButtonNext=下一步(&N) >
ButtonInstall=安装(&I)
ButtonOK=确定
ButtonCancel=取消
ButtonYes=是(&Y)
ButtonNo=否(&N)
ButtonFinish=完成(&F)
ButtonBrowse=浏览(&R)...
ButtonNewFolder=新建文件夹(&M)
WelcomeLabel1=欢迎使用 [name] 安装向导
WelcomeLabel2=即将把 [name/ver] 安装到你的电脑。%n%n建议在继续前关闭正在运行的 {#AppName} 实例。
ClickNext=点击「下一步」继续，或点击「取消」退出安装程序。
WizardSelectDir=选择安装位置
SelectDirDesc=要把 [name] 安装到哪个文件夹？
SelectDirLabel3=安装程序将把 [name] 安装到以下文件夹。
SelectDirBrowseLabel=要继续，请点击「下一步」。若需更改文件夹，请点击「浏览」。
DiskSpaceGBLabel=至少需要 [gb] GB 可用磁盘空间。
DiskSpaceMBLabel=至少需要 [mb] MB 可用磁盘空间。
WizardSelectTasks=选择附加任务
SelectTasksDesc=还需要执行哪些附加选项？
SelectTasksLabel2=请选择安装 [name] 时希望启用的附加选项，然后点击「下一步」。
WizardReady=准备安装
ReadyLabel1=安装程序已准备好将 [name] 安装到你的电脑。
ReadyLabel2a=点击「安装」开始安装，或点击「上一步」查看与修改设置。
ReadyMemoDir=安装目录：
ReadyMemoTasks=附加选项：
WizardInstalling=正在安装
InstallingLabel=正在安装 [name]，请稍候…
FinishedHeadingLabel=已完成 [name] 安装
FinishedLabelNoIcons=安装程序已将 [name] 安装到你的电脑。
FinishedLabel=安装程序已将 [name] 安装到你的电脑。你可以点击「完成」直接启动应用。
ClickFinish=点击「完成」退出安装向导。
ExitSetupTitle=退出安装
ExitSetupMessage=安装尚未完成。如果现在退出，应用将不会被安装。%n%n确定要退出安装吗？
ConfirmUninstall=确定要彻底卸载 %1 及其所有组件吗？
UninstallStatusLabel=正在从电脑中移除 %1，请稍候…
UninstalledAll=已成功卸载 %1。

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加选项："
Name: "autostart"; Description: "开机自动启动以保持桌面课前提醒"; GroupDescription: "附加选项："; Flags: unchecked

[InstallDelete]
; WIN-05: 升级安装前清理旧版 flutter_assets，防止遗留废弃资源文件
Type: filesandordirs; Name: "{app}\data\flutter_assets"

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{group}\卸载 {#AppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "SimpleSchedule"; ValueData: """{app}\{#AppExeName}"""; Flags: uninsdeletevalue; Tasks: autostart
; WIN-05: 卸载时清理窗口位置记忆注册表键
Root: HKCU; Subkey: "Software\SimpleSchedule"; Flags: uninsdeletekey

[Run]
Filename: "{app}\{#AppExeName}"; Description: "启动 {#AppName}"; Flags: nowait postinstall skipifsilent
