// Shared by the packaged isolated-world reader and the module worker. Never
// copy an untrusted object. Filter each optional field independently.
globalThis.arriveMusicText = value => {
  if (typeof value !== 'string' || value.length > 1024 || /[\p{Cc}\p{Cs}\p{Zl}\p{Zp}\p{Bidi_Control}]/u.test(value)) return
  const text = value.trim().normalize('NFC')
  if (!text || text.includes('://') || /^www\./i.test(text) || [...text].length > 160 ||
      new TextEncoder().encode(text).length > 512) return
  return text
}
