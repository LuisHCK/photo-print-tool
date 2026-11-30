#pragma once

#include "printer.h"

#include <string>
#include <utility>
#include <vector>

namespace photo_print {

/// Translate the UI settings into the CUPS job options for the destination,
/// validated against its PPD and including the vendor companion options
/// (e.g. Epson EPIJ_*) a raw CUPS job needs for quality settings to apply.
std::vector<std::pair<std::string, std::string>> build_job_options(
    const JobSettings& settings);

} // namespace photo_print
