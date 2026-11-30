#include "bridge.h"
#include "pdf_renderer.h"

#import <Foundation/Foundation.h>
#import <cups/cups.h>

#include <algorithm>
#include <memory>
#include <string>

#include <nlohmann/json.hpp>

using json = nlohmann::json;

@class PrintHandler;

namespace {

std::string ToStdString(NSString *value) {
  return value ? std::string([value UTF8String]) : std::string();
}

} // namespace

// Handlers stay alive until they resolve their JS promise, including while an
// asynchronous PDF render is in flight.
static NSMutableArray<PrintHandler *> *gActivePrintHandlers = nil;

// ---------------------------------------------------------------------------
// PrintHandler — coordinates one print request:
//   render PDF (platform PdfRenderer) → submit to the printer → resolve JS
// ---------------------------------------------------------------------------
@interface PrintHandler : NSObject

@property (nonatomic, copy) NSString *printId;
@property (nonatomic, assign) webview::webview *webviewRef;
@property (nonatomic, copy) NSString *printerId;
@property (nonatomic, copy) NSString *colorMode;
@property (nonatomic, copy) NSString *qualityResolution;
@property (nonatomic, copy) NSString *qualityModeOption;
@property (nonatomic, copy) NSString *qualityModeId;
@property (nonatomic, copy) NSString *paperSizeId;
@property (nonatomic, copy) NSString *mediaType;
@property (nonatomic, assign) int copies;
@property (nonatomic, assign) int qualityDpi;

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
- (void)submitPdf:(NSData *)pdfData;
- (void)finishWithResult:(const json &)result;
- (void)failWithError:(NSString *)message;
@end

static void TrackPrintHandler(PrintHandler *handler) {
  if (!gActivePrintHandlers) {
    gActivePrintHandlers = [[NSMutableArray alloc] init];
  }
  [gActivePrintHandlers addObject:handler];
}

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
  [_printerId release];
  [_colorMode release];
  [_qualityResolution release];
  [_qualityModeOption release];
  [_qualityModeId release];
  [_paperSizeId release];
  [_mediaType release];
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
  self.printerId = [NSString stringWithUTF8String:printerId.c_str()];
  self.colorMode = [NSString stringWithUTF8String:colorMode.c_str()];
  self.qualityResolution = [NSString stringWithUTF8String:qualityResolution.c_str()];
  self.qualityModeOption = [NSString stringWithUTF8String:qualityModeOption.c_str()];
  self.qualityModeId = [NSString stringWithUTF8String:qualityModeId.c_str()];
  self.paperSizeId = [NSString stringWithUTF8String:paperSizeId.c_str()];
  self.mediaType = [NSString stringWithUTF8String:mediaType.c_str()];
  self.copies = copies;
  self.qualityDpi = qualityDpi;

  photo_print::PrintDocument document;
  document.pageHtml = html;
  document.pageWidthMm = widthMm;
  document.pageHeightMm = heightMm;
  document.pageCount = std::max(1, pageCount);

  TrackPrintHandler(self);

  NSLog(@"[PrintHandler] rendering %d page(s)…", document.pageCount);
  auto renderer = photo_print::create_pdf_renderer();
  renderer->renderAsync(document, [self](photo_print::PdfResult result) {
    if (!result.ok) {
      NSString *message = [NSString stringWithUTF8String:result.error.c_str()];
      [self failWithError:message ?: @"PDF rendering failed"];
      return;
    }

    NSData *pdfData = [NSData dataWithBytes:result.data.data()
                                     length:result.data.size()];
    [self submitPdf:pdfData];
  });
}

- (void)submitPdf:(NSData *)pdfData {
  if (pdfData.length == 0) {
    [self failWithError:@"PDF rendering returned no data"];
    return;
  }

  photo_print::JobSettings settings;
  settings.printerId = ToStdString(self.printerId);
  settings.colorMode = ToStdString(self.colorMode);
  settings.qualityDpi = self.qualityDpi;
  settings.qualityResolution = ToStdString(self.qualityResolution);
  settings.qualityModeOption = ToStdString(self.qualityModeOption);
  settings.qualityModeId = ToStdString(self.qualityModeId);
  settings.paperSizeId = ToStdString(self.paperSizeId);
  settings.mediaType = ToStdString(self.mediaType);
  settings.copies = self.copies;

  std::string bytes((const char *)pdfData.bytes, pdfData.length);
  photo_print::PrintSubmissionResult submission =
      photo_print::submit_pdf(settings, bytes);

  if (submission.jobId > 0) {
    [self finishWithResult:json{
      {"jobId", std::to_string(submission.jobId)},
      {"status", "queued"}
    }];
  } else {
    [self failWithError:[NSString stringWithFormat:@"Print failed: %s",
                          submission.error.c_str()]];
  }
}

- (void)finishWithResult:(const json &)result {
  // Removing the handler below may drop its last reference, so keep it alive
  // for the remainder of this call.
  [[self retain] autorelease];
  if (gActivePrintHandlers) {
    [gActivePrintHandlers removeObjectIdenticalTo:self];
  }
  if (_webviewRef) {
    _webviewRef->resolve(std::string([_printId UTF8String]), 0, result.dump());
  }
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

  // Async print bind — renders through the platform PdfRenderer and submits
  // through the platform printer, then resolves the JS promise.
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

    // The handler keeps itself alive in gActivePrintHandlers until
    // finishWithResult: resolves the promise.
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
