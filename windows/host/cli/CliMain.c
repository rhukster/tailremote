#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

static void appendStr(wchar_t* dst, size_t cap, size_t* len, const wchar_t* src) {
    while (*src && *len + 1 < cap) {
        dst[(*len)++] = *src++;
    }
    dst[*len] = L'\0';
}

static const wchar_t* skipArg0(const wchar_t* p) {
    while (*p == L' ' || *p == L'\t') ++p;
    if (*p == L'"') {
        ++p;
        while (*p && *p != L'"') ++p;
        if (*p == L'"') ++p;
    } else {
        while (*p && *p != L' ' && *p != L'\t') ++p;
    }
    while (*p == L' ' || *p == L'\t') ++p;
    return p;
}

void mainCRTStartup(void) {
    wchar_t exePath[MAX_PATH];
    DWORD n = GetModuleFileNameW(NULL, exePath, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) ExitProcess(1);

    DWORD slash = n;
    while (slash > 0 && exePath[slash - 1] != L'\\' && exePath[slash - 1] != L'/') --slash;
    exePath[slash] = L'\0';

    const wchar_t* rest = skipArg0(GetCommandLineW());
    const BOOL hasArgs = (*rest != L'\0');

    static wchar_t cmdBuf[32768];
    size_t len = 0;
    appendStr(cmdBuf, 32768, &len, L"\"");
    appendStr(cmdBuf, 32768, &len, exePath);
    appendStr(cmdBuf, 32768, &len, L"TailRemote.exe\"");
    if (hasArgs) {
        appendStr(cmdBuf, 32768, &len, L" ");
        appendStr(cmdBuf, 32768, &len, rest);
    }

    STARTUPINFOW si;
    SecureZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    if (hasArgs) {
        si.dwFlags = STARTF_USESTDHANDLES;
        si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
        si.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
        si.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    }

    PROCESS_INFORMATION pi;
    SecureZeroMemory(&pi, sizeof(pi));
    DWORD flags = hasArgs ? 0 : (DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP);
    if (!CreateProcessW(NULL, cmdBuf, NULL, NULL, hasArgs ? TRUE : FALSE, flags, NULL, NULL, &si, &pi)) {
        ExitProcess(1);
    }
    if (!hasArgs) {
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        ExitProcess(0);
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exitCode = 1;
    GetExitCodeProcess(pi.hProcess, &exitCode);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    ExitProcess(exitCode);
}
