#pragma once
#include <string>
#include <vector>

namespace tv {
bool isCliCommand(const std::vector<std::string>& args);
int runCli(const std::vector<std::string>& args, bool attachConsole);
std::vector<std::string> commandLineArgs();
}
