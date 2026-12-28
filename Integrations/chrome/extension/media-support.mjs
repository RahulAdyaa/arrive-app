// Chrome 106 introduced MessageSender.documentId and document-targeted sendMessage.
// Keep downloads on 105. Never substitute a tab-wide command for a document.
export function supportsBrowserMusic(browser = globalThis.navigator) {
  const chromium = browser?.userAgentData?.brands?.find(({brand}) =>
    brand === 'Chromium' || brand === 'Google Chrome')
  const version = chromium?.version ?? /\bChrome\/(\d+)/.exec(browser?.userAgent)?.[1]
  return Number.parseInt(version, 10) >= 106
}
