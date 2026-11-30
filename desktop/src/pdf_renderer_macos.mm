#include "pdf_renderer.h"

#import <Cocoa/Cocoa.h>
#import <PDFKit/PDFKit.h>
#import <WebKit/WebKit.h>

#include <algorithm>
#include <memory>
#include <utility>

namespace {

// CSS lays out at 96dpi, but WKWebView draws PDF output at 72 points per inch.
// Zooming by 72/96 keeps the mm-based pages at their true physical size.
constexpr double kCssPxToPdfPtScale = 72.0 / 96.0;
constexpr NSTimeInterval kNavigationTimeout = 10.0;
constexpr NSTimeInterval kPageTimeout = 30.0;

constexpr double kMmPerInch = 25.4;
constexpr double kPdfPointsPerInch = 72.0;

/// The serialized pages are a fragment; wrap them so the default body margin
/// does not shift content off the page origin, and mirror the Tailwind
/// `relative` class the page divs rely on for absolute slot positioning.
NSString *WrapPrintPages(NSString *pages) {
  return [NSString stringWithFormat:
      @"<!DOCTYPE html><html><head><meta charset=\"utf-8\">"
       "<style>html,body{margin:0;padding:0;background:#fff}"
       ".print-page{position:relative}</style>"
       "</head><body>%@</body></html>",
      pages];
}

} // namespace

// Renders one PrintDocument. The task retains itself while WebKit/PDFKit work
// is in flight and releases itself after the callback has been delivered.
@interface PrintPdfTask : NSObject <WKNavigationDelegate>

@property (nonatomic, assign) CGSize pageSizePt;
@property (nonatomic, assign) int pageCount;
@property (nonatomic, assign) int currentPage;
@property (nonatomic, retain) WKWebView *webView;
@property (nonatomic, retain) NSMutableArray<NSData *> *pagePdfs;
@property (nonatomic, retain) NSTimer *timeoutTimer;
@property (nonatomic, assign) BOOL finished;

- (instancetype)initWithPageSize:(CGSize)pageSize
                       pageCount:(int)pageCount
                        callback:(photo_print::PdfCallback)callback;
- (void)startWithHTML:(NSString *)html;
- (void)renderNextPage;
- (void)finishWithMergedPdf;
- (void)finishWithError:(NSString *)message;
- (void)finishWithResult:(photo_print::PdfResult)result;

@end

@implementation PrintPdfTask {
  photo_print::PdfCallback *_callback;
}

- (instancetype)initWithPageSize:(CGSize)pageSize
                       pageCount:(int)pageCount
                        callback:(photo_print::PdfCallback)callback {
  self = [super init];
  if (self) {
    _pageSizePt = pageSize;
    _pageCount = std::max(1, pageCount);
    _callback = new photo_print::PdfCallback(std::move(callback));
  }
  return self;
}

- (void)dealloc {
  [_webView release];
  [_pagePdfs release];
  [_timeoutTimer release];
  delete _callback;
  [super dealloc];
}

- (void)startWithHTML:(NSString *)html {
  [self retain]; // balanced in -finishWithResult:

  self.pagePdfs = [NSMutableArray arrayWithCapacity:(NSUInteger)self.pageCount];

  WKWebViewConfiguration *configuration = [[[WKWebViewConfiguration alloc] init] autorelease];
  self.webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0,
                                                             self.pageSizePt.width,
                                                             self.pageSizePt.height)
                                    configuration:configuration];
  self.webView.navigationDelegate = self;
  self.webView.pageZoom = kCssPxToPdfPtScale;

  NSTimeInterval timeout = kNavigationTimeout + kPageTimeout * self.pageCount;
  self.timeoutTimer = [NSTimer scheduledTimerWithTimeInterval:timeout
                                                       target:self
                                                     selector:@selector(handleTimeout:)
                                                     userInfo:nil
                                                      repeats:NO];

  [self.webView loadHTMLString:WrapPrintPages(html)
                       baseURL:[NSURL URLWithString:@"about:blank"]];
}

- (void)handleTimeout:(NSTimer *)timer {
  [self finishWithError:@"PDF rendering timed out"];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
  [self renderNextPage];
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
  [self finishWithError:error.localizedDescription];
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
  [self finishWithError:error.localizedDescription];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  [self finishWithError:@"Web content process terminated while rendering"];
}

#pragma mark - Rendering

- (void)renderNextPage {
  if (self.finished) return;

  if (self.currentPage >= self.pageCount) {
    [self finishWithMergedPdf];
    return;
  }

  // Pages are stacked vertically, so each page is a page-height rect further
  // down. createPDF renders content outside the visible viewport, so the web
  // view can stay sized to a single page.
  const int pageNumber = self.currentPage + 1;
  WKPDFConfiguration *configuration = [[WKPDFConfiguration alloc] init];
  configuration.rect = CGRectMake(0,
                                  self.pageSizePt.height * self.currentPage,
                                  self.pageSizePt.width,
                                  self.pageSizePt.height);

  [self.webView createPDFWithConfiguration:configuration
                         completionHandler:^(NSData *data, NSError *error) {
    if (self.finished) return;

    if (error || data.length == 0) {
      NSString *message = error
          ? error.localizedDescription
          : [NSString stringWithFormat:@"Page %d produced no PDF data", pageNumber];
      [self finishWithError:message];
      return;
    }

    [self.pagePdfs addObject:data];
    self.currentPage += 1;
    [self renderNextPage];
  }];

  [configuration release];
}

- (void)finishWithMergedPdf {
  if (self.pagePdfs.count == 0) {
    [self finishWithError:@"No print pages were rendered"];
    return;
  }

  NSData *pdfData = self.pagePdfs.firstObject;
  if (self.pagePdfs.count > 1) {
    // CUPS takes a single document, so combine the per-page PDFs into one
    // multi-page PDF. pageDocuments keeps the source PDFs alive until the
    // merged data has been produced.
    NSMutableArray<PDFDocument *> *pageDocuments =
        [NSMutableArray arrayWithCapacity:self.pagePdfs.count];
    PDFDocument *combined = [[PDFDocument alloc] init];
    for (NSData *pageData in self.pagePdfs) {
      PDFDocument *pageDocument = [[PDFDocument alloc] initWithData:pageData];
      if (pageDocument.pageCount < 1) {
        [pageDocument release];
        [combined release];
        [self finishWithError:@"Could not read a generated page PDF"];
        return;
      }
      [pageDocuments addObject:pageDocument];
      [combined insertPage:[pageDocument pageAtIndex:0] atIndex:combined.pageCount];
      [pageDocument release];
    }
    pdfData = [combined dataRepresentation];
    [combined release];

    if (pdfData.length == 0) {
      [self finishWithError:@"Could not combine page PDFs"];
      return;
    }
  }

  photo_print::PdfResult result;
  result.ok = true;
  result.data.assign((const char *)pdfData.bytes, pdfData.length);
  [self finishWithResult:std::move(result)];
}

#pragma mark - Completion

- (void)finishWithError:(NSString *)message {
  photo_print::PdfResult result;
  result.ok = false;
  result.error = message ? [message UTF8String] : "PDF rendering failed";
  [self finishWithResult:std::move(result)];
}

- (void)finishWithResult:(photo_print::PdfResult)result {
  if (self.finished) return;
  self.finished = YES;

  [self.timeoutTimer invalidate];
  self.timeoutTimer = nil;
  self.webView.navigationDelegate = nil;
  self.webView = nil;

  photo_print::PdfCallback callback;
  if (_callback) {
    callback = std::move(*_callback);
    delete _callback;
    _callback = nullptr;
  }

  if (callback) {
    callback(std::move(result));
  }

  [self release]; // balances the retain in -startWithHTML:
}

@end

namespace photo_print {
namespace {

struct SyncRenderState {
  bool done = false;
  PdfResult result;
};

class MacPdfRenderer : public PdfRenderer {
 public:
  void renderAsync(const PrintDocument& document, PdfCallback callback) override {
    NSString *html = [NSString stringWithUTF8String:document.pageHtml.c_str()];
    if (!html) {
      callback(PdfResult{false, "", "Print HTML is not valid UTF-8"});
      return;
    }

    CGSize pageSize = CGSizeMake(document.pageWidthMm * kPdfPointsPerInch / kMmPerInch,
                                 document.pageHeightMm * kPdfPointsPerInch / kMmPerInch);
    PrintPdfTask *task = [[PrintPdfTask alloc] initWithPageSize:pageSize
                                                      pageCount:std::max(1, document.pageCount)
                                                       callback:std::move(callback)];
    [task startWithHTML:html];
    [task release]; // the task retains itself until it finishes
  }

  PdfResult renderSync(const PrintDocument& document) override {
    auto state = std::make_shared<SyncRenderState>();
    renderAsync(document, [state](PdfResult result) {
      state->result = std::move(result);
      state->done = true;
    });

    NSTimeInterval timeout = kNavigationTimeout + kPageTimeout * std::max(1, document.pageCount);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!state->done && [deadline timeIntervalSinceNow] > 0) {
      [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                               beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }

    if (!state->done) {
      return PdfResult{false, "", "PDF rendering timed out"};
    }
    return state->result;
  }
};

} // namespace

std::unique_ptr<PdfRenderer> create_pdf_renderer() {
  return std::make_unique<MacPdfRenderer>();
}

} // namespace photo_print
