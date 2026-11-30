#include "bridge.h"
#include "printer_macos.h"

#import <Cocoa/Cocoa.h>
#import <PDFKit/PDFKit.h>
#import <WebKit/WebKit.h>
#import <cups/cups.h>

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <nlohmann/json.hpp>
#include <sys/stat.h>
#include <unistd.h>

using json = nlohmann::json;

// Associated-object keys
static const void *kHandlerKey    = &kHandlerKey;
static const void *kPrinterIdKey  = &kPrinterIdKey;
static const void *kCopiesKey     = &kCopiesKey;
static const void *kColorModeKey  = &kColorModeKey;
static const void *kQualityDpiKey = &kQualityDpiKey;
static const void *kQualityResolutionKey = &kQualityResolutionKey;
static const void *kQualityModeOptionKey = &kQualityModeOptionKey;
static const void *kQualityModeIdKey = &kQualityModeIdKey;
static const void *kPaperSizeIdKey = &kPaperSizeIdKey;
static const void *kMediaTypeKey  = &kMediaTypeKey;

// ---------------------------------------------------------------------------
// PrintHandler — owns an offscreen WKWebView and chains:
//   loadHTML → didFinishNavigation → createPDF → PDF callback → cupsPrintFile
// ---------------------------------------------------------------------------
@interface PrintHandler : NSObject <WKNavigationDelegate>

@property (nonatomic, retain) WKWebView *webView;
@property (nonatomic, copy) NSString *printId;
@property (nonatomic, assign) webview::webview *webviewRef;
@property (nonatomic, retain) NSMutableArray<NSData *> *pagePdfs;
@property (nonatomic, assign) int pageCount;
@property (nonatomic, assign) int currentPage;

- (instancetype)initWithWebview:(webview::webview *)w
                        printId:(const std::string &)id;

- (void)startWithHTML:(const std::string &)html
              widthMm:(double)widthMm
             heightMm:(double)heightMm
            pageCount:(int)pageCount
            printerId:(const std::string &)printerId
               copies:(int)copies
            colorMode:(const std::string &)colorMode
           qualityDpi:(int)qualityDpi
    qualityResolution:(const std::string &)qualityResolution
      qualityModeOption:(const std::string &)qualityModeOption
          qualityModeId:(const std::string &)qualityModeId
          paperSizeId:(const std::string &)paperSizeId
            mediaType:(const std::string &)mediaType;

@end

@interface PrintHandler ()
- (void)renderNextPage:(WKWebView *)webView;
- (NSData *)combinedPagePDFs;
@end

@implementation PrintHandler

- (instancetype)initWithWebview:(webview::webview *)w
                        printId:(const std::string &)id {
  self = [super init];
  if (self) {
    _webviewRef = w;
    _printId = [[NSString alloc] initWithUTF8String:id.c_str()];
  }
  return self;
}

- (void)dealloc {
  [_printId release];
  [_webView release];
  [_pagePdfs release];
  [super dealloc];
}

- (void)startWithHTML:(const std::string &)html
              widthMm:(double)widthMm
             heightMm:(double)heightMm
            pageCount:(int)pageCount
            printerId:(const std::string &)printerId
               copies:(int)copies
            colorMode:(const std::string &)colorMode
           qualityDpi:(int)qualityDpi
    qualityResolution:(const std::string &)qualityResolution
      qualityModeOption:(const std::string &)qualityModeOption
          qualityModeId:(const std::string &)qualityModeId
          paperSizeId:(const std::string &)paperSizeId
            mediaType:(const std::string &)mediaType {
  CGFloat pageWidthPt = widthMm * 72.0 / 25.4;
  CGFloat pageHeightPt = heightMm * 72.0 / 25.4;
  self.pageCount = std::max(1, pageCount);

  WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
  self.webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, pageWidthPt, pageHeightPt)
                                    configuration:config];
  [config release];
  self.webView.navigationDelegate = self;
  // CSS lays out at 96dpi, but WKWebView draws PDF output at 72 points per inch.
  // Zooming by 72/96 keeps the mm-based pages at their true physical size.
  self.webView.pageZoom = 72.0 / 96.0;

  // Keep the handler alive via associated object until the operation finishes.
  objc_setAssociatedObject(self.webView, kHandlerKey, self,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);

  // Attach CUPS options
  NSString *nsPrinterId = [[NSString alloc] initWithUTF8String:printerId.c_str()];
  NSString *nsColorMode = [[NSString alloc] initWithUTF8String:colorMode.c_str()];
  NSString *nsQualityResolution = [[NSString alloc] initWithUTF8String:qualityResolution.c_str()];
  NSString *nsQualityModeOption = [[NSString alloc] initWithUTF8String:qualityModeOption.c_str()];
  NSString *nsQualityModeId = [[NSString alloc] initWithUTF8String:qualityModeId.c_str()];
  NSString *nsPaperSizeId = [[NSString alloc] initWithUTF8String:paperSizeId.c_str()];
  NSString *nsMediaType = [[NSString alloc] initWithUTF8String:mediaType.c_str()];
  NSNumber *nsCopies = [[NSNumber alloc] initWithInt:copies];
  NSNumber *nsQualityDpi = [[NSNumber alloc] initWithInt:qualityDpi];

  objc_setAssociatedObject(self.webView, kPrinterIdKey, nsPrinterId,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kCopiesKey, nsCopies,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kColorModeKey, nsColorMode,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kQualityDpiKey, nsQualityDpi,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kQualityResolutionKey, nsQualityResolution,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kQualityModeOptionKey, nsQualityModeOption,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kQualityModeIdKey, nsQualityModeId,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kPaperSizeIdKey, nsPaperSizeId,
                           OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self.webView, kMediaTypeKey, nsMediaType,
                           OBJC_ASSOCIATION_RETAIN);

  [nsPrinterId release];
  [nsColorMode release];
  [nsQualityResolution release];
  [nsQualityModeOption release];
  [nsQualityModeId release];
  [nsPaperSizeId release];
  [nsMediaType release];
  [nsCopies release];
  [nsQualityDpi release];

  NSLog(@"[PrintHandler] loading HTML (len=%zu) into offscreen WKWebView…",
        html.size());
  NSString *nsHtml = [[NSString alloc] initWithUTF8String:html.c_str()];
  // The serialized pages are a fragment; wrap them so the default body margin
  // does not shift content off the page origin, and mirror the Tailwind
  // `relative` class the page divs rely on for absolute slot positioning.
  NSString *documentHtml = [NSString stringWithFormat:
      @"<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
       "<style>html,body{margin:0;padding:0;background:#fff}"
       ".print-page{position:relative}</style>"
       "</head><body>%@</body></html>",
      nsHtml];
  [self.webView loadHTMLString:documentHtml baseURL:[NSURL URLWithString:@"about:blank"]];
  [nsHtml release];
}

// -----------------------------------------------------------------------
#pragma mark - WKNavigationDelegate
// -----------------------------------------------------------------------

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
  NSLog(@"[PrintHandler] didFinishNavigation → generating PDF…");
  [self generatePDFFromWebView:webView];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
  NSLog(@"[PrintHandler] didFailNavigation: %@", error);
  [self failWithError:[NSString stringWithFormat:@"Navigation failed: %@",
                        error.localizedDescription]];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
  NSLog(@"[PrintHandler] didFailProvisionalNavigation: %@", error);
  [self failWithError:[NSString stringWithFormat:@"Provisional navigation failed: %@",
                        error.localizedDescription]];
}

// -----------------------------------------------------------------------
#pragma mark - PDF / CUPS
// -----------------------------------------------------------------------

- (void)generatePDFFromWebView:(WKWebView *)webView {
  self.currentPage = 0;
  self.pagePdfs = [NSMutableArray arrayWithCapacity:(NSUInteger)self.pageCount];
  [self renderNextPage:webView];
}

- (void)renderNextPage:(WKWebView *)webView {
  if (self.currentPage >= self.pageCount) {
    NSData *pdfData = [self combinedPagePDFs];
    if (!pdfData) {
      [self failWithError:@"PDF merge failed"];
      return;
    }
    NSLog(@"[PrintHandler] PDF ready (%lu bytes, %d page(s))",
          (unsigned long)pdfData.length, self.pageCount);
    [self sendToPrinter:pdfData webView:webView];
    return;
  }

  CGFloat w = webView.frame.size.width;
  CGFloat h = webView.frame.size.height;
  int pageNumber = self.currentPage + 1;

  // The serialized pages are stacked vertically, so each page is a
  // page-height rect further down. createPDF renders content outside the
  // visible viewport, so the web view can stay sized to a single page.
  WKPDFConfiguration *pdfConfig = [[WKPDFConfiguration alloc] init];
  pdfConfig.rect = CGRectMake(0, h * self.currentPage, w, h);

  __block PrintHandler *blockSelf = self;
  [webView createPDFWithConfiguration:pdfConfig
                    completionHandler:^(NSData *data, NSError *error) {
    if (error) {
      NSLog(@"[PrintHandler] PDF generation error on page %d: %@", pageNumber, error);
      [blockSelf failWithError:[NSString stringWithFormat:
                                 @"PDF generation failed: %@",
                                 error.localizedDescription]];
      return;
    }
    if (!data || data.length == 0) {
      NSLog(@"[PrintHandler] PDF data is empty on page %d", pageNumber);
      [blockSelf failWithError:@"PDF generation returned no data"];
      return;
    }
    [blockSelf.pagePdfs addObject:data];
    blockSelf.currentPage += 1;
    [blockSelf renderNextPage:webView];
  }];

  [pdfConfig release];
}

- (NSData *)combinedPagePDFs {
  if (self.pagePdfs.count == 0) return nil;
  if (self.pagePdfs.count == 1) return [self.pagePdfs objectAtIndex:0];

  // CUPS takes a single document, so combine the per-page PDFs into one
  // multi-page PDF. pageDocuments retains the source PDFs until the merged
  // data has been produced.
  NSMutableArray<PDFDocument *> *pageDocuments =
      [NSMutableArray arrayWithCapacity:self.pagePdfs.count];
  PDFDocument *combined = [[PDFDocument alloc] init];
  for (NSData *pageData in self.pagePdfs) {
    PDFDocument *pageDocument = [[PDFDocument alloc] initWithData:pageData];
    if (!pageDocument || pageDocument.pageCount < 1) {
      NSLog(@"[PrintHandler] could not read a generated page PDF");
      [pageDocument release];
      [combined release];
      return nil;
    }
    [pageDocuments addObject:pageDocument];
    [combined insertPage:[pageDocument pageAtIndex:0] atIndex:combined.pageCount];
    [pageDocument release];
  }
  NSData *pdfData = [combined dataRepresentation];
  [combined release];
  return pdfData;
}

- (void)sendToPrinter:(NSData *)pdfData webView:(WKWebView *)webView {
  // Retrieve CUPS options
  NSString *printerId = objc_getAssociatedObject(webView, kPrinterIdKey);
  NSString *colorMode = objc_getAssociatedObject(webView, kColorModeKey);
  int qualityDpi = [objc_getAssociatedObject(webView, kQualityDpiKey) intValue];
  NSString *qualityResolution = objc_getAssociatedObject(webView, kQualityResolutionKey);
  NSString *qualityModeOption = objc_getAssociatedObject(webView, kQualityModeOptionKey);
  NSString *qualityModeId = objc_getAssociatedObject(webView, kQualityModeIdKey);
  NSString *paperSizeId = objc_getAssociatedObject(webView, kPaperSizeIdKey);
  NSString *mediaType = objc_getAssociatedObject(webView, kMediaTypeKey);
  int copies = [objc_getAssociatedObject(webView, kCopiesKey) intValue];

  // Write PDF to a temp file (CUPS daemon must be able to read it)
  NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"%@.pdf", [[NSUUID UUID] UUIDString]]];
  if (![pdfData writeToFile:tmpPath atomically:YES]) {
    [self failWithError:@"Failed to write temporary PDF"];
    return;
  }
  NSLog(@"[PrintHandler] temp file written: %s", [tmpPath UTF8String]);

  // Verify the file exists and is readable by CUPS daemon
  const char *cPath = [tmpPath fileSystemRepresentation];
  if (access(cPath, R_OK) != 0) {
    NSLog(@"[PrintHandler] ERROR: temp file not accessible: %s (errno=%d)", cPath, errno);
    [self failWithError:[NSString stringWithFormat:@"Temp file not accessible: %s",
                          strerror(errno)]];
    return;
  }
  // Make sure it's world-readable (CUPS daemon may run as _lp)
  chmod(cPath, 0644);

  // Build CUPS options
  // The option set (including driver-specific companion options) is shared
  // with MacPrinter so both print paths send identical jobs.
  auto str = [](NSString *s) { return std::string(s ? [s UTF8String] : ""); };
  photo_print::JobSettings settings;
  settings.printerId = str(printerId);
  settings.colorMode = str(colorMode);
  settings.qualityDpi = qualityDpi;
  settings.qualityResolution = str(qualityResolution);
  settings.qualityModeOption = str(qualityModeOption);
  settings.qualityModeId = str(qualityModeId);
  settings.paperSizeId = str(paperSizeId);
  settings.mediaType = str(mediaType);
  settings.copies = copies;

  std::vector<cups_option_t> cupsOpts;
  for (const auto &kv : photo_print::build_job_options(settings)) {
    cups_option_t o;
    o.name = strdup(kv.first.c_str());
    o.value = strdup(kv.second.c_str());
    cupsOpts.push_back(o);
    NSLog(@"[PrintHandler] option %s=%s", o.name, o.value);
  }

  const char *printer = [printerId UTF8String];
  const char *filePath = [tmpPath fileSystemRepresentation];

  NSLog(@"[PrintHandler] calling cupsPrintFile(printer=%s)…", printer);
  int jobId = cupsPrintFile(printer, filePath, "Photo Print",
                             (int)cupsOpts.size(), cupsOpts.data());
  NSLog(@"[PrintHandler] cupsPrintFile returned jobId=%d", jobId);

  // Clean up
  [[NSFileManager defaultManager] removeItemAtPath:tmpPath error:nil];
  for (auto &o : cupsOpts) {
    free(o.name);
    free(o.value);
  }

  // Build result JSON
  json result;
  if (jobId > 0) {
    result["jobId"] = std::to_string(jobId);
    result["status"] = "queued";
    NSLog(@"[PrintHandler] success: jobId=%d", jobId);
  } else {
    ipp_status_t ippErr = cupsLastError();
    const char *errStr = cupsLastErrorString();
    NSLog(@"[PrintHandler] cupsPrintFile failed: jobId=%d ippError=%d (%s) systemErr=%d",
          jobId, ippErr, errStr ? errStr : "null", errno);
    result["jobId"] = "";
    result["status"] = "failed";
    result["error"] = errStr ? errStr : cupsGetOption("error", cupsOpts.size(), cupsOpts.data());
    result["ippStatus"] = ippErr;
  }

  [self finishWithResult:result];
}

- (void)finishWithResult:(const json &)result {
  _webviewRef->resolve(
      std::string([_printId UTF8String]), 0, result.dump());
  // Break retain cycle — handler will be deallocated
  objc_setAssociatedObject(_webView, kHandlerKey, nil,
                           OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)failWithError:(NSString *)message {
  NSLog(@"[PrintHandler] ERROR: %@", message);
  json err;
  err["jobId"] = "";
  err["status"] = "failed";
  err["error"] = [message UTF8String];
  [self finishWithResult:err];
}

@end

// ---------------------------------------------------------------------------
// Bridge C++ implementation
// ---------------------------------------------------------------------------

namespace photo_print {

Bridge::Bridge(webview::webview& w, std::unique_ptr<Printer> printer)
    : m_w(w), m_printer(std::move(printer)) {
  // Health-check: verify webview ↔ native bridge is alive
  w.bind("ping", [](const std::string& /*req*/) -> std::string {
    return "\"pong\"";
  });

  w.bind("getPrinters", [this](const std::string& /*req*/) -> std::string {
    return m_printer->getPrinters();
  });

  // Async print bind — uses offscreen WKWebView with callback chaining.
  // NOTE: avoid the name "print" — it collides with window.print, and
  // webview's onBind() throws for existing window properties.
  w.bind("printPhoto",
      [this](const std::string& id, const std::string& req, void* /*arg*/) {
    NSLog(@"[Bridge] async print bind called, id=%s", id.c_str());

    auto args = json::parse(req);
    auto opts = json::parse(args[0].get<std::string>());

    std::string pageHtml = opts["pageHtml"];
    double widthMm = opts["pageWidthMm"];
    double heightMm = opts["pageHeightMm"];
    int pageCount = std::max(1, opts.value("pageCount", 1));
    std::string printerId = opts["printerId"];
    int copies = opts.value("copies", 1);
    std::string colorMode = opts.value("colorMode", "color");
    int qualityDpi = opts.value("qualityDpi", 300);
    std::string qualityResolution = opts.value("qualityResolution", "");
    std::string qualityModeOption = opts.value("qualityModeOption", "");
    std::string qualityModeId = opts.value("qualityModeId", "");
    std::string paperSizeId = opts.value("paperSizeId", "");
    std::string mediaType = opts.value("mediaType", "");

    NSLog(@"[Bridge] print: printer=%s copies=%d pages=%d color=%s quality=%d resolution=%s mode=%s:%s",
          printerId.c_str(), copies, pageCount, colorMode.c_str(), qualityDpi,
          qualityResolution.c_str(), qualityModeOption.c_str(),
          qualityModeId.c_str());

    PrintHandler *handler = [[PrintHandler alloc] initWithWebview:&m_w
                                                          printId:id];
    [handler startWithHTML:pageHtml
                   widthMm:widthMm
                  heightMm:heightMm
                 pageCount:pageCount
                 printerId:printerId
                    copies:copies
                 colorMode:colorMode
                qualityDpi:qualityDpi
         qualityResolution:qualityResolution
           qualityModeOption:qualityModeOption
               qualityModeId:qualityModeId
               paperSizeId:paperSizeId
                 mediaType:mediaType];
    [handler release];

    // The handler is kept alive by the associated object on the WKWebView
    // (set in startWithHTML:). It will be released when finishWithResult:
    // removes that association.
  }, nullptr);

  // Cancel print job by ID
  w.bind("cancelPrintJob", [this](const std::string& id, const std::string& req, void* /*arg*/) {
    auto args = json::parse(req);
    auto opts = json::parse(args[0].get<std::string>());
    std::string printerId = opts["printerId"];
    int jobId = opts["jobId"];

    ipp_status_t status = cupsCancelJob2(CUPS_HTTP_DEFAULT, printerId.c_str(), jobId, 0);
    json result;
    if (status == IPP_STATUS_OK) {
      result["status"] = "cancelled";
    } else {
      result["status"] = "failed";
      result["error"] = cupsLastErrorString();
    }
    m_w.resolve(id, 0, result.dump());
  }, nullptr);

  // Inject JS API so the frontend can call native functions via window.__native__
  w.init(R"(
    window.__native__ = {
      ping: () => window.__webview__.call("ping"),
      printer: {
        getPrinters: () => window.__webview__.call("getPrinters"),
        print: (opts) => window.__webview__.call("printPhoto", JSON.stringify(opts)),
        cancelPrintJob: (opts) => window.__webview__.call("cancelPrintJob", JSON.stringify(opts))
      }
    };
  )");
}

} // namespace photo_print
