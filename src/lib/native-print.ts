export interface PaperSize {
  id: string
  name: string
  widthMm: number
  heightMm: number
}

export interface PrintQuality {
  dpi: number
  name: string
  /**
   * The printer's native resolution option (PPD choice / IPP
   * printer-resolution), e.g. "720x720dpi". This is what actually has to be
   * sent to CUPS for the selected quality to take effect.
   */
  resolution?: string
  x?: number
  y?: number
}

export interface MediaType {
  id: string
  /** Human-readable name reported by the printer driver (e.g. "Photo Paper Glossy"). */
  name?: string
}

/** A driver-specific quality mode (e.g. Epson "Best Quality", HP "Normal"). */
export interface PrintQualityMode {
  /** PPD option keyword, e.g. "EPIJ_Qual". */
  option: string
  /** PPD choice value, e.g. "307". */
  id: string
  name: string
  isDefault?: boolean
}

export interface PrinterInfo {
  id: string
  name: string
  isDefault: boolean
  paperSizes: PaperSize[]
  qualities: PrintQuality[]
  qualityModes: PrintQualityMode[]
  paperTypes: MediaType[]
  supportsColor: boolean
  supportsGrayscale: boolean
}

export interface NativePrintOptions {
  pageHtml: string
  pageWidthMm: number
  pageHeightMm: number
  /** Number of print pages serialized in pageHtml, stacked vertically. */
  pageCount: number
  printerId: string
  copies: number
  colorMode: 'color' | 'grayscale'
  qualityDpi: number
  /** PPD resolution choice to send as the CUPS "Resolution" option. */
  qualityResolution?: string
  /** PPD option keyword for the selected driver quality mode (e.g. "EPIJ_Qual"). */
  qualityModeOption?: string
  /** PPD choice value for the selected driver quality mode (e.g. "307"). */
  qualityModeId?: string
  /** PWG media name of the selected paper size (sent as CUPS "media"). */
  paperSizeId?: string
  mediaType?: string
  orientation: 'portrait' | 'landscape'
}

export interface PrintResult {
  jobId: string
  status: 'queued' | 'completed' | 'failed'
  error?: string
}

export interface CancelOptions {
  printerId: string
  jobId: number
}

declare global {
  interface Window {
    __native__?: {
      ping(): Promise<string>
      printer: {
        getPrinters(): Promise<PrinterInfo[]>
        print(opts: NativePrintOptions): Promise<PrintResult>
        cancelPrintJob(opts: CancelOptions): Promise<void>
      }
    }
  }
}

let lastPrintJob: CancelOptions | null = null

export function getLastPrintJob(): CancelOptions | null {
  return lastPrintJob
}

export function clearLastPrintJob(): void {
  lastPrintJob = null
}

export const nativePrint = {
  isAvailable(): boolean {
    return typeof window !== 'undefined' && !!window.__native__
  },

  async getPrinters(): Promise<PrinterInfo[]> {
    return await window.__native__!.printer.getPrinters()
  },

  async print(options: NativePrintOptions): Promise<PrintResult> {
    const result = await window.__native__!.printer.print(options)
    if (result.jobId) {
      lastPrintJob = { printerId: options.printerId, jobId: Number(result.jobId) }
    }
    return result
  },

  async cancelPrintJob(): Promise<void> {
    if (!lastPrintJob) return
    await window.__native__!.printer.cancelPrintJob(lastPrintJob)
    lastPrintJob = null
  },
}

export interface SerializedPrintPages {
  /** Outer HTML of every print page, in order, without the section wrapper. */
  pageHtml: string
  pageCount: number
}

export async function serializePrintPages(): Promise<SerializedPrintPages> {
  const section = document.querySelector('.print-pages')
  if (!section) return { pageHtml: '', pageCount: 0 }

  const clone = section.cloneNode(true) as HTMLElement
  const imgs = clone.querySelectorAll<HTMLImageElement>('img[src^="blob:"]')

  await Promise.all(Array.from(imgs).map(async (img) => {
    try {
      const resp = await fetch(img.src)
      const blob = await resp.blob()
      img.src = await new Promise<string>((resolve) => {
        const reader = new FileReader()
        reader.onloadend = () => resolve(reader.result as string)
        reader.readAsDataURL(blob)
      })
    } catch { /* keep original src */ }
  }))

  const pages = Array.from(clone.children) as HTMLElement[]
  return {
    pageHtml: pages.map((el) => el.outerHTML).join('\n'),
    pageCount: pages.length
  }
}

export interface PrintSubmission {
  printerId: string
  paperSizeId: string
  paperSizes: PaperSize[]
  colorMode: 'color' | 'grayscale'
  qualityDpi: number
  qualities: PrintQuality[]
  qualityModeId: string | null
  qualityModes: PrintQualityMode[]
  copies: number
  mediaTypeId?: string
}

export async function submitNativePrint(
  settings: PrintSubmission
): Promise<{ ok: true } | { ok: false; message: string }> {
  const { pageHtml, pageCount } = await serializePrintPages()
  if (!pageHtml || pageCount === 0) return { ok: false, message: 'No print pages found' }

  const selectedPaper = settings.paperSizes.find(
    (s) => s.id === settings.paperSizeId
  )

  const selectedQuality = settings.qualities.find(
    (q) => q.dpi === settings.qualityDpi
  )

  const selectedQualityMode = settings.qualityModes.find(
    (m) => m.id === settings.qualityModeId
  )

  const result = await nativePrint.print({
    pageHtml,
    pageWidthMm: selectedPaper?.widthMm ?? 150,
    pageHeightMm: selectedPaper?.heightMm ?? 100,
    pageCount,
    printerId: settings.printerId,
    copies: settings.copies,
    colorMode: settings.colorMode,
    qualityDpi: settings.qualityDpi,
    qualityResolution: selectedQuality?.resolution,
    qualityModeOption: selectedQualityMode?.option,
    qualityModeId: selectedQualityMode?.id,
    paperSizeId: settings.paperSizeId || undefined,
    mediaType: settings.mediaTypeId ?? undefined,
    orientation: 'portrait',
  })

  if (result.status === 'failed') {
    return { ok: false, message: result.error ?? 'Print failed' }
  }

  return { ok: true }
}
