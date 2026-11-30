#pragma once

#include <memory>
#include <string>

namespace photo_print {

/// Print settings shared by every platform backend. Fields that are specific
/// to CUPS/PPD (qualityResolution, qualityMode*, paperSizeId, mediaType) are
/// passed through by platforms that have an equivalent native concept.
struct JobSettings {
  std::string printerId;
  std::string colorMode = "color";  // "color" | "grayscale"
  int qualityDpi = 300;
  std::string qualityResolution;    // PPD Resolution choice, e.g. "720x720dpi"
  std::string qualityModeOption;    // PPD quality option keyword, e.g. "EPIJ_Qual"
  std::string qualityModeId;        // PPD quality choice, e.g. "307"
  std::string paperSizeId;          // PWG media name
  std::string mediaType;            // PPD MediaType choice
  int copies = 1;
};

struct PrintSubmissionResult {
  int jobId = 0;
  std::string error;
};

/// Input schema for print():
///   {
///     "pageHtml": string,      // Self-contained HTML of every print page, stacked
///     "pageWidthMm": number,
///     "pageHeightMm": number,
///     "pageCount": number,     // Number of pages in pageHtml
///     "printerId": string,
///     "copies": number,
///     "colorMode": "color" | "grayscale",
///     "qualityDpi": number,
///     "qualityResolution": string,  // optional PPD resolution, e.g. "720x720dpi"
///     "qualityModeOption": string,  // optional PPD quality option keyword, e.g. "EPIJ_Qual"
///     "qualityModeId": string,      // optional PPD quality choice, e.g. "307"
///     "paperSizeId": string,        // optional PWG media name, e.g. "na_index-4x6_4x6in"
///     "mediaType": string           // optional
///   }
///
/// Output:
///   { "jobId": string, "status": "queued"|"failed", "error"?: string }

class Printer {
public:
  virtual ~Printer() = default;

  virtual std::string getPrinters() = 0;
  virtual std::string print(const std::string& jsonOptions) = 0;
};

/// Create the platform-specific Printer implementation.
std::unique_ptr<Printer> create_printer();

/// Write `pdfData` to a temporary file and submit it to the destination,
/// returning the platform job id (0 on failure, with `error` set).
PrintSubmissionResult submit_pdf(const JobSettings& settings,
                                 const std::string& pdfData);

} // namespace photo_print
