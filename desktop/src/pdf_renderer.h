#pragma once

#include <functional>
#include <memory>
#include <string>

namespace photo_print {

/// One print job as produced by the web UI. Every page is already laid out in
/// a self-contained HTML fragment (images inlined as data URLs) and stacked
/// vertically in `pageHtml`.
struct PrintDocument {
  std::string pageHtml;
  double pageWidthMm = 0.0;
  double pageHeightMm = 0.0;
  int pageCount = 1;
};

/// Result of rendering a PrintDocument to a single multi-page PDF.
struct PdfResult {
  bool ok = false;
  std::string data;   // PDF bytes when ok (may contain NUL bytes)
  std::string error;  // human-readable failure reason when !ok
};

/// Invoked exactly once on the main thread when rendering finishes.
using PdfCallback = std::function<void(PdfResult result)>;

/// Turns a PrintDocument into one multi-page PDF.
///
/// This is the platform boundary for PDF creation: callers never depend on a
/// particular web engine or PDF toolkit. Implement it per platform:
///
/// Implement this interface per platform:
///
///   - macOS: WKWebView + PDFKit (pdf_renderer_macos.mm)
///   - Windows: WebView2 PrintToPdfStream
///   - Linux: WebKitGTK print operation
///
/// Implementations own every detail of that platform's renderer: offscreen
/// view setup, CSS/DPI scaling, capturing each page, and combining the pages.
///
/// Calls must be made on the main thread.
class PdfRenderer {
 public:
  virtual ~PdfRenderer() = default;

  /// Start rendering asynchronously. The callback is invoked once, on the
  /// main thread.
  virtual void renderAsync(const PrintDocument& document, PdfCallback callback) = 0;

  /// Blocking variant for callers that already own a run loop.
  virtual PdfResult renderSync(const PrintDocument& document) = 0;
};

/// Create the renderer implementation for the current platform.
std::unique_ptr<PdfRenderer> create_pdf_renderer();

} // namespace photo_print
