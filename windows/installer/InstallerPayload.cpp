#include "InstallerInternal.h"
#include "I18n.h"
#include "LzmaBcj.h"
#include "WinFs.h"
#include <windows.h>
#include <algorithm>
#include <cstdint>
#include <string_view>
#include <utility>
#include <optional>
#include <vector>

namespace installer {
namespace fs = tv::fs;
constexpr int kPayloadResId = 201;

static bool parseTarNumStrict(const uint8_t *field, size_t len, uint64_t &out) {
    if (len > 0 && (field[0] & 0x80) != 0) {
        if ((field[0] & 0x40) != 0) return false;
        uint64_t v = field[0] & 0x7Fu;
        for (size_t i = 1; i < len; ++i) {
            if (v > (UINT64_MAX >> 8)) return false;
            v = (v << 8) | field[i];
        }
        out = v;
        return true;
    }
    size_t i = 0;
    while (i < len && (field[i] == ' ' || field[i] == '\0')) ++i;
    uint64_t v = 0;
    for (; i < len; ++i) {
        uint8_t c = field[i];
        if (c == ' ' || c == '\0') break;
        if (c < '0' || c > '7') return false;
        if (v > (UINT64_MAX >> 3)) return false;
        v = (v << 3) | static_cast<uint64_t>(c - '0');
    }
    out = v;
    return true;
}

static bool isReservedDosSegment(std::string_view part) {
    auto dot = part.find('.');
    std::string_view base = (dot == std::string_view::npos) ? part : part.substr(0, dot);
    if (base.size() < 3 || base.size() > 4) return false;
    char up[4]{};
    for (size_t i = 0; i < base.size(); ++i) {
        unsigned char c = static_cast<unsigned char>(base[i]);
        up[i] = (c >= 'a' && c <= 'z') ? static_cast<char>(c - 'a' + 'A') : static_cast<char>(c);
    }
    std::string_view u(up, base.size());
    if (u == "CON" || u == "PRN" || u == "AUX" || u == "NUL") return true;
    if (u.size() == 4 && u[3] >= '1' && u[3] <= '9') {
        auto pfx = u.substr(0, 3);
        if (pfx == "COM" || pfx == "LPT") return true;
    }
    return false;
}

static bool sanitizeTarPathStrict(const std::string &raw, std::wstring &relOut) {
    if (raw.empty() || raw[0] == '/' || raw[0] == '\\' || raw.find('\0') != std::string::npos) return false;
    std::wstring built;
    size_t pos = 0;
    while (pos < raw.size()) {
        while (pos < raw.size() && (raw[pos] == '/' || raw[pos] == '\\')) ++pos;
        if (pos >= raw.size()) break;
        size_t end = pos;
        while (end < raw.size() && raw[end] != '/' && raw[end] != '\\') ++end;
        std::string_view seg(raw.data() + pos, end - pos);
        pos = end;
        if (seg == ".") continue;
        if (seg == ".." || seg.back() == '.' || seg.back() == ' ') return false;
        if (isReservedDosSegment(seg)) return false;
        for (unsigned char c : seg) {
            if (c < 0x20 || c == ':' || c == '<' || c == '>' || c == '"' || c == '|' || c == '?' || c == '*')
                return false;
        }
        built = fs::join(built, tv::i18n::toWide(std::string(seg)));
    }
    if (built.empty() || fs::isAbsolute(built)) return false;
    relOut = std::move(built);
    return true;
}

static bool extractTarStrict(const uint8_t *data, size_t size, const std::wstring &stageDir,
                             std::wstring &errOut, DWORD *winErrOut = nullptr) {
    size_t off = 0;
    std::string paxPath, gnuName;
    std::optional<uint64_t> paxSize;
    while (off + 512 <= size) {
        const uint8_t *hdr = data + off;
        bool allZero = true;
        for (int i = 0; i < 512; ++i) {
            if (hdr[i] != 0) { allZero = false; break; }
        }
        if (allZero) break;

        uint64_t entryLen = 0;
        if (!parseTarNumStrict(hdr + 124, 12, entryLen) || entryLen > UINT64_MAX - 511u) {
            errOut = L"Could not unpack the installer files.";
            return false;
        }
        char type = static_cast<char>(hdr[156]);
        size_t dataOff = off + 512;
        uint64_t padded = (entryLen + 511u) & ~uint64_t(511u);
        if (entryLen > size || dataOff > size - static_cast<size_t>(entryLen) || padded > size - dataOff) {
            errOut = L"Could not unpack the installer files.";
            return false;
        }
        size_t nextOff = dataOff + static_cast<size_t>(padded);

        if (type == 'L') {
            size_t n = static_cast<size_t>(entryLen);
            while (n > 0 && data[dataOff + n - 1] == 0) --n;
            if (n == 0 || n > 4096) { errOut = L"Could not unpack the installer files."; return false; }
            gnuName.assign(reinterpret_cast<const char *>(data + dataOff), n);
            off = nextOff;
            continue;
        }
        if (type == 'x') {
            size_t p = 0;
            while (p < static_cast<size_t>(entryLen)) {
                size_t numStart = p;
                size_t rem = static_cast<size_t>(entryLen) - numStart;
                uint64_t recLen = 0;
                while (p < static_cast<size_t>(entryLen) && data[dataOff + p] >= '0' && data[dataOff + p] <= '9') {
                    uint64_t d = static_cast<uint64_t>(data[dataOff + p] - '0');
                    if (recLen > (rem - d) / 10u) { errOut = L"Could not unpack the installer files."; return false; }
                    recLen = recLen * 10u + d;
                    ++p;
                }
                if (p == numStart || p >= static_cast<size_t>(entryLen) || data[dataOff + p] != ' ' ||
                    recLen < static_cast<uint64_t>(p - numStart) + 2u || recLen > rem ||
                    data[dataOff + numStart + static_cast<size_t>(recLen) - 1] != '\n') {
                    errOut = L"Could not unpack the installer files.";
                    return false;
                }
                ++p;
                size_t kvEnd = numStart + static_cast<size_t>(recLen) - 1;
                size_t eq = p;
                while (eq < kvEnd && data[dataOff + eq] != '=') ++eq;
                if (eq < kvEnd) {
                    std::string_view k(reinterpret_cast<const char *>(data + dataOff + p), eq - p);
                    std::string_view v(reinterpret_cast<const char *>(data + dataOff + eq + 1), kvEnd - (eq + 1));
                    if (k == "path") {
                        if (v.empty() || v.size() > 4096) { errOut = L"Could not unpack the installer files."; return false; }
                        paxPath.assign(v);
                    } else if (k == "size") {
                        if (v.empty()) { errOut = L"Could not unpack the installer files."; return false; }
                        uint64_t sz = 0;
                        for (char c : v) {
                            if (c < '0' || c > '9') { errOut = L"Could not unpack the installer files."; return false; }
                            uint64_t d = static_cast<uint64_t>(c - '0');
                            if (sz > (UINT64_MAX - d) / 10u) { errOut = L"Could not unpack the installer files."; return false; }
                            sz = sz * 10u + d;
                        }
                        paxSize = sz;
                    }
                }
                p = numStart + static_cast<size_t>(recLen);
            }
            off = nextOff;
            continue;
        }
        if (type == 'g') { off = nextOff; continue; }
        if (type != '0' && type != '\0' && type != '5') {
            errOut = L"Could not unpack the installer files.";
            return false;
        }

        if (paxSize.has_value()) {
            entryLen = *paxSize;
            if (entryLen > UINT64_MAX - 511u) { errOut = L"Could not unpack the installer files."; return false; }
            padded = (entryLen + 511u) & ~uint64_t(511u);
            if (entryLen > size || dataOff > size - static_cast<size_t>(entryLen) || padded > size - dataOff) {
                errOut = L"Could not unpack the installer files.";
                return false;
            }
            nextOff = dataOff + static_cast<size_t>(padded);
        }

        std::string rawPath;
        if (!paxPath.empty()) rawPath = paxPath;
        else if (!gnuName.empty()) rawPath = gnuName;
        else {
            size_t prefLen = 0;
            while (prefLen < 155 && hdr[345 + prefLen] != '\0') ++prefLen;
            size_t nameLen = 0;
            while (nameLen < 100 && hdr[nameLen] != '\0') ++nameLen;
            if (prefLen > 0) {
                rawPath.assign(reinterpret_cast<const char *>(hdr + 345), prefLen);
                rawPath.push_back('/');
                rawPath.append(reinterpret_cast<const char *>(hdr), nameLen);
            } else {
                rawPath.assign(reinterpret_cast<const char *>(hdr), nameLen);
            }
        }
        paxPath.clear();
        gnuName.clear();
        paxSize.reset();

        std::wstring relPath;
        if (!sanitizeTarPathStrict(rawPath, relPath)) {
            errOut = L"Could not unpack the installer files.";
            return false;
        }
        auto outPath = fs::join(stageDir, relPath);
        if (type == '5') {
            if (!fs::createDirectories(outPath)) {
                if (winErrOut) *winErrOut = GetLastError();
                errOut = L"Could not unpack the installer files.";
                return false;
            }
        } else {
            if (!fs::createDirectories(fs::parentPath(outPath))) {
                if (winErrOut) *winErrOut = GetLastError();
                errOut = L"Could not unpack the installer files.";
                return false;
            }
            HANDLE f = CreateFileW(outPath.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                                   FILE_ATTRIBUTE_NORMAL, nullptr);
            if (f == INVALID_HANDLE_VALUE) {
                if (winErrOut) *winErrOut = GetLastError();
                errOut = L"Could not unpack the installer files.";
                return false;
            }
            size_t writtenTotal = 0;
            while (writtenTotal < static_cast<size_t>(entryLen)) {
                DWORD chunk = static_cast<DWORD>(std::min<size_t>(static_cast<size_t>(entryLen) - writtenTotal, 1024u * 1024u));
                DWORD written = 0;
                if (!WriteFile(f, data + dataOff + writtenTotal, chunk, &written, nullptr) || written != chunk) {
                    const DWORD writeErr = GetLastError();
                    CloseHandle(f);
                    if (winErrOut) *winErrOut = writeErr ? writeErr : ERROR_WRITE_FAULT;
                    errOut = L"Could not unpack the installer files.";
                    return false;
                }
                writtenTotal += written;
            }
            CloseHandle(f);
        }
        off = nextOff;
    }
    if (!paxPath.empty() || paxSize.has_value() || !gnuName.empty()) {
        errOut = L"Could not unpack the installer files.";
        return false;
    }
    return true;
}

bool extractProtectedPayloadFromSetupExe(const std::wstring &setupExePath,
                                         std::wstring &stageDirOut,
                                         std::wstring &errOut,
                                         DWORD *winErrOut) {
    if (winErrOut) *winErrOut = 0;
    HMODULE mod = LoadLibraryExW(setupExePath.c_str(), nullptr, LOAD_LIBRARY_AS_DATAFILE);
    if (!mod) {
        DWORD err = GetLastError();
        if (winErrOut) *winErrOut = err;
        errOut = L"Could not open the installer package.";
        return false;
    }
    struct ModuleGuard {
        HMODULE h = nullptr;
        ~ModuleGuard() { if (h) FreeLibrary(h); }
    } modGuard{mod};
    HRSRC res = FindResourceW(mod, MAKEINTRESOURCEW(kPayloadResId), RT_RCDATA);
    HGLOBAL loaded = res ? LoadResource(mod, res) : nullptr;
    DWORD resSize = res ? SizeofResource(mod, res) : 0;
    const void *resData = loaded ? LockResource(loaded) : nullptr;
    if (!resData || resSize == 0) {
        errOut = L"Could not unpack the installer files.";
        return false;
    }

    TrLzmaHeader hdr{};
    if (!TrLzmaParseHeader(static_cast<const uint8_t *>(resData), resSize, &hdr)) {
        errOut = L"Could not unpack the installer files.";
        return false;
    }
    std::vector<uint8_t> tarData(static_cast<size_t>(hdr.uncompressedSize));
    std::vector<uint16_t> probs((hdr.probsBytes + 1u) / sizeof(uint16_t));
    int okDecomp = TrLzmaBcjDecode(static_cast<const uint8_t *>(resData), resSize,
                                   tarData.data(), tarData.size(),
                                   probs.data(), probs.size() * sizeof(uint16_t));
    FreeLibrary(modGuard.h);
    modGuard.h = nullptr;
    if (!okDecomp) {
        errOut = L"Could not unpack the installer files.";
        return false;
    }
    SIZE_T actualSize = tarData.size();

    std::wstring tmp = fs::tempDirectory();
    LARGE_INTEGER qpc{};
    QueryPerformanceCounter(&qpc);
    uint64_t nonce = (static_cast<uint64_t>(GetCurrentProcessId()) << 32) ^
                     static_cast<uint64_t>(qpc.QuadPart) ^ static_cast<uint64_t>(GetTickCount64());
    std::wstring stageDir;
    bool created = false;
    DWORD createErr = 0;
    for (uint64_t attempt = 0; attempt < 32; ++attempt) {
        stageDir = fs::join(tmp, L"TailRemote-elev-" + std::to_wstring(nonce + attempt * 0x9E3779B97F4A7C15ULL));
        if (CreateDirectoryW(stageDir.c_str(), nullptr)) {
            created = true;
            break;
        }
        createErr = GetLastError();
        if (createErr != ERROR_ALREADY_EXISTS) break;
    }
    if (!created) {
        if (winErrOut) *winErrOut = createErr;
        errOut = L"Could not prepare the install folder.";
        return false;
    }
    if (!hardenInstallDirAcl(stageDir, errOut, winErrOut) ||
        !extractTarStrict(tarData.data(), actualSize, stageDir, errOut, winErrOut)) {
        fs::removeAll(stageDir);
        return false;
    }
    stageDirOut = std::move(stageDir);
    return true;
}

} // namespace installer
