#pragma once
#include <windows.h>
#include <cstdint>
#include <optional>
#include <string>

namespace installer {
extern std::wstring gVersion;
extern std::wstring gSetupExe;
extern std::wstring gPayloadDir;
extern DWORD gSetupUiPid;

struct InstallerLaunchArgs {
    bool uninstall = false;
    bool silent = false;
    bool openPanelAfterSilent = false;
    std::optional<bool> silentRemoteUnlock;
    bool runInstallWorker = false;
    bool runUninstallWorker = false;
    std::wstring workerDir;
    bool workerSvc = true;
    bool workerDesk = false;
};

bool isElevated();
bool isServiceInstalled();
bool isSafeInstallDir(const std::wstring &dir, std::wstring &errOut);
std::wstring selfPath();
std::wstring defaultInstallDir();
bool hardenInstallDirAcl(const std::wstring &targetDir, std::wstring &errOut, DWORD *winErrOut = nullptr);
bool extractProtectedPayloadFromSetupExe(const std::wstring &setupExePath, std::wstring &stageDirOut,
                                         std::wstring &errOut, DWORD *winErrOut = nullptr);
bool performInstall(const std::wstring &targetDirStr, bool installService, bool desktopShortcut,
                    std::wstring &errOut, uint32_t *codeOut = nullptr);
bool performUninstall(std::wstring &errOut, uint32_t *codeOut = nullptr);
InstallerLaunchArgs parseInstallerCommandLine(const std::wstring &defaultDir, std::string &langOut);
std::optional<int> runInstallerWorkerOrSilent(const InstallerLaunchArgs &args, const std::wstring &installDir);
bool runElevatedSetupWorker(HWND owner, bool uninstall, const std::wstring &dir, bool svc, bool desk,
                            std::wstring &errOut);
int runInstaller(HINSTANCE instance, int show);
} // namespace installer
