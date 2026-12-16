#include "SetupError.h"
#include <cstdio>
#include <cstdlib>
#include <vector>

namespace {

int gFailures = 0;

void check(bool cond, const char* expr, int line) {
    if (!cond) {
        std::fprintf(stderr, "FAIL line %d: %s\n", line, expr);
        ++gFailures;
    }
}

#define CHECK(expr) check(static_cast<bool>(expr), #expr, __LINE__)

struct MockScmOps {
    uint32_t openScmErr = 0;
    uint32_t openSvcErr = 0;
    std::vector<uint32_t> createSvcErrs = {0};
    uint32_t changeConfigErr = 0;
    uint32_t deleteSvcErr = 0;
    std::vector<std::pair<uint32_t, tv::ServiceStatusInfo>> statusSeq;
    uint32_t startSvcErr = 0;

    int createCalls = 0;
    int changeCalls = 0;
    int deleteCalls = 0;
    int closeCalls = 0;
    int descCalls = 0;
    int startCalls = 0;
    int sleepCalls = 0;
    size_t statusIdx = 0;

    uint32_t openScm() { return openScmErr; }
    uint32_t openService() { return openSvcErr; }
    uint32_t createService() {
        size_t i = static_cast<size_t>(createCalls++);
        if (i >= createSvcErrs.size()) return createSvcErrs.back();
        return createSvcErrs[i];
    }
    uint32_t changeConfig() {
        ++changeCalls;
        return changeConfigErr;
    }
    uint32_t deleteService() {
        ++deleteCalls;
        return deleteSvcErr;
    }
    void closeService() { ++closeCalls; }
    void setDescription() { ++descCalls; }
    uint32_t queryStatus(tv::ServiceStatusInfo& out) {
        if (statusSeq.empty()) {
            out = {tv::kSvcRunning, 0};
            return 0;
        }
        size_t i = statusIdx < statusSeq.size() ? statusIdx++ : statusSeq.size() - 1;
        out = statusSeq[i].second;
        return statusSeq[i].first;
    }
    uint32_t startService() {
        ++startCalls;
        return startSvcErr;
    }
    void sleepMs(uint32_t) { ++sleepCalls; }
};

void testPackUnpack() {
    using namespace tv;
    const SetupStage stages[] = {
        SetupStage::InvalidInstallDir, SetupStage::ExtractPayload, SetupStage::PrepareInstallDir,
        SetupStage::HardenPermissions, SetupStage::CopyFiles,      SetupStage::ServiceOpenScm,
        SetupStage::ServiceConfig,     SetupStage::ServiceStart,   SetupStage::ServiceLaunch,
        SetupStage::ServiceRemove,     SetupStage::Uninstall,
    };
    const uint32_t errs[] = {0u, 2u, 5u, 32u, 1072u, 1460u, 0xFFFFFu};
    for (SetupStage st : stages) {
        for (uint32_t e : errs) {
            uint32_t packed = packSetupError(st, e);
            CHECK(isPackedSetupError(packed));
            CHECK(unpackSetupStage(packed) == st);
            CHECK(unpackSetupWinErr(packed) == e);
            CHECK((packed & 0x80000000u) == 0u);
            CHECK(packed != 0u && packed != 1223u && packed != 259u);
        }
    }
    uint32_t clamped = packSetupError(SetupStage::CopyFiles, 0x123456u);
    CHECK(isPackedSetupError(clamped));
    CHECK(unpackSetupStage(clamped) == SetupStage::CopyFiles);
    CHECK(unpackSetupWinErr(clamped) == kSetupWinErrMask);

    CHECK(!isPackedSetupError(0u));
    CHECK(!isPackedSetupError(1u));
    CHECK(!isPackedSetupError(2u));
    CHECK(!isPackedSetupError(6u));
    CHECK(!isPackedSetupError(259u));
    CHECK(!isPackedSetupError(1223u));
    CHECK(!isPackedSetupError(0xC0000005u));
    CHECK(!isPackedSetupError(packSetupError(SetupStage::None, 2u)));
}

void testFormatSetupError() {
    using namespace tv;
    CHECK(formatSetupError(packSetupError(SetupStage::InvalidInstallDir, 0u)) ==
          L"Choose a different install folder.");
    CHECK(formatSetupError(packSetupError(SetupStage::ExtractPayload, 0u)) ==
          L"Could not unpack the installer files.");
    CHECK(formatSetupError(packSetupError(SetupStage::PrepareInstallDir, 5u)) ==
          L"Could not prepare the install folder.");
    CHECK(formatSetupError(packSetupError(SetupStage::HardenPermissions, 5u)) ==
          L"Could not set up the install folder.");
    CHECK(formatSetupError(packSetupError(SetupStage::CopyFiles, 32u)) ==
          L"Could not copy all files. Close TailRemote and try again.");
    CHECK(formatSetupError(packSetupError(SetupStage::ServiceOpenScm, 5u)) ==
          L"TailRemote was installed, but Remote Unlock could not be set up.");
    CHECK(formatSetupError(packSetupError(SetupStage::ServiceConfig, 2u)) ==
          L"TailRemote was installed, but Remote Unlock could not be set up.");
    CHECK(formatSetupError(packSetupError(SetupStage::ServiceLaunch, 5u)) ==
          L"TailRemote was installed, but Remote Unlock could not be set up.");
    CHECK(formatSetupError(packSetupError(SetupStage::ServiceStart, 1053u)) ==
          L"TailRemote was installed, but Remote Unlock could not start.");
    CHECK(formatSetupError(packSetupError(SetupStage::ServiceRemove, 5u)) ==
          L"Could not remove Remote Unlock.");
    CHECK(formatSetupError(packSetupError(SetupStage::Uninstall, 5u)) ==
          L"Uninstall could not be completed.");
    CHECK(formatSetupError(1u) == L"Installation could not be completed.");
    CHECK(formatSetupError(1u, true) == L"Uninstall could not be completed.");

    const SetupStage stages[] = {
        SetupStage::InvalidInstallDir, SetupStage::ExtractPayload, SetupStage::PrepareInstallDir,
        SetupStage::HardenPermissions, SetupStage::CopyFiles,      SetupStage::ServiceOpenScm,
        SetupStage::ServiceConfig,     SetupStage::ServiceStart,   SetupStage::ServiceLaunch,
        SetupStage::ServiceRemove,     SetupStage::Uninstall,
    };
    for (SetupStage st : stages) {
        const std::wstring msg = formatSetupError(packSetupError(st, 1053u));
        CHECK(msg.find(L"Windows error") == std::wstring::npos);
        CHECK(msg.find(L"code ") == std::wstring::npos);
        CHECK(msg.find(L"1053") == std::wstring::npos);
    }
}

void testServiceFlowMatrix() {
    using namespace tv;

    // 1. Fresh install succeeds
    {
        MockScmOps ops;
        ops.openSvcErr = kWinErrServiceDoesNotExist;
        ops.statusSeq = {{0, {kSvcStopped, 0}}, {0, {kSvcRunning, 0}}};
        CHECK(runInstallServiceFlow(ops) == 0u);
        CHECK(ops.createCalls == 1 && ops.startCalls == 1 && ops.descCalls == 1);
    }

    // 2. Healthy existing running service
    {
        MockScmOps ops;
        ops.statusSeq = {{0, {kSvcRunning, 0}}};
        CHECK(runInstallServiceFlow(ops) == 0u);
        CHECK(ops.changeCalls == 1 && ops.startCalls == 0 && ops.deleteCalls == 0);
    }

    // 3. Stopped service with missing config (error 2): DeleteService fails -> preserves error 2, never starts
    {
        MockScmOps ops;
        ops.changeConfigErr = kWinErrFileNotFound;
        ops.deleteSvcErr = 5u;
        ops.statusSeq = {{0, {kSvcStopped, 0}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceConfig, kWinErrFileNotFound));
        CHECK(ops.deleteCalls == 1 && ops.createCalls == 0 && ops.startCalls == 0);
    }

    // 4. Stopped service with missing config (error 2): DeleteService + CreateService recovers
    {
        MockScmOps ops;
        ops.changeConfigErr = kWinErrFileNotFound;
        ops.statusSeq = {{0, {kSvcStopped, 0}}, {0, {kSvcStopped, 0}}, {0, {kSvcRunning, 0}}};
        CHECK(runInstallServiceFlow(ops) == 0u);
        CHECK(ops.deleteCalls == 1 && ops.closeCalls == 1 && ops.createCalls == 1 && ops.startCalls == 1);
    }

    // 5. Stopped service with missing config (error 2): CreateService stays marked-for-delete (1072)
    {
        MockScmOps ops;
        ops.changeConfigErr = kWinErrFileNotFound;
        ops.createSvcErrs = {kWinErrServiceMarkedForDelete};
        ops.statusSeq = {{0, {kSvcStopped, 0}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceConfig, kWinErrServiceMarkedForDelete));
        CHECK(ops.createCalls == 11 && ops.startCalls == 0);
    }

    // 6. Transient ERROR_SERVICE_MARKED_FOR_DELETE recovers on retry
    {
        MockScmOps ops;
        ops.changeConfigErr = kWinErrServiceMarkedForDelete;
        ops.createSvcErrs = {kWinErrServiceMarkedForDelete, kWinErrServiceMarkedForDelete, 0u};
        ops.statusSeq = {{0, {kSvcStopped, 0}}, {0, {kSvcStopped, 0}}, {0, {kSvcRunning, 0}}};
        CHECK(runInstallServiceFlow(ops) == 0u);
        CHECK(ops.deleteCalls == 0 && ops.closeCalls == 1 && ops.createCalls == 3 && ops.startCalls == 1);
    }

    // 7. ERROR_ACCESS_DENIED (5): never calls DeleteService
    {
        MockScmOps ops;
        ops.changeConfigErr = 5u;
        ops.statusSeq = {{0, {kSvcStopped, 0}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceConfig, 5u));
        CHECK(ops.deleteCalls == 0 && ops.createCalls == 0 && ops.startCalls == 0);
    }

    // 8. Running service config failure: never calls DeleteService
    {
        MockScmOps ops;
        ops.changeConfigErr = kWinErrFileNotFound;
        ops.statusSeq = {{0, {kSvcRunning, 0}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceConfig, kWinErrFileNotFound));
        CHECK(ops.deleteCalls == 0 && ops.startCalls == 0);
    }

    // 9. StartServiceW failure preserves error
    {
        MockScmOps ops;
        ops.statusSeq = {{0, {kSvcStopped, 0}}};
        ops.startSvcErr = 1053u;
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceStart, 1053u));
    }

    // 10. Immediate SERVICE_STOPPED after start captures dwWin32ExitCode
    {
        MockScmOps ops;
        ops.statusSeq = {{0, {kSvcStopped, 0}}, {0, {kSvcStopped, 1067u}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceStart, 1067u));
    }

    // 11. Startup poll timeout returns ERROR_TIMEOUT (1460)
    {
        MockScmOps ops;
        ops.statusSeq = {{0, {kSvcStopped, 0}}, {0, {kSvcStartPending, 0}}};
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceStart, kWinErrTimeout));
    }

    // 12. OpenServiceW non-1060 error does not fall through to CreateServiceW
    {
        MockScmOps ops;
        ops.openSvcErr = 5u;
        uint32_t rc = runInstallServiceFlow(ops);
        CHECK(rc == packSetupError(SetupStage::ServiceConfig, 5u));
        CHECK(ops.createCalls == 0);
    }
}

} // namespace

int main() {
    testPackUnpack();
    testFormatSetupError();
    testServiceFlowMatrix();
    if (gFailures) {
        std::fprintf(stderr, "test_setup_error: %d failure(s)\n", gFailures);
        return 1;
    }
    std::printf("test_setup_error: all passed\n");
    return 0;
}
