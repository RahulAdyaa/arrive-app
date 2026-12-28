import { sites } from './sites.mjs'
import { supportsBrowserMusic } from './media-support.mjs'

const enable = document.querySelector('#enable')
const disable = document.querySelector('#disable')
const status = document.querySelector('#status')
const boxes = Object.entries(sites).map(([site, host]) => ({
  input: document.getElementById(site), origin: 'https://' + host + '/*'
}))
const supported = supportsBrowserMusic()
let granted = new Set()
let scripting = false
let saving = false
function buttons() {
  const count = boxes.filter(row => row.input.checked).length
  enable.textContent = granted.size ? 'Apply changes' : 'Enable browser music'
  enable.disabled = !supported || !count || (scripting && boxes.every(row => row.input.checked === granted.has(row.origin)))
  disable.disabled = !granted.size && !scripting
}
async function refresh() {
  if (saving) return
  const {permissions, origins} = await chrome.permissions.getAll()
  if (saving) return
  scripting = permissions.includes('scripting')
  granted = new Set(boxes.map(row => row.origin).filter(origin => origins?.includes(origin)))
  for (const {input, origin} of boxes) {
    input.checked = scripting && granted.has(origin)
    input.disabled = !supported
  }
  if (!supported) status.textContent = 'Browser music requires Chrome 106 or later. Downloads are still available.'
  buttons()
}
for (const {input} of boxes) input.addEventListener('change', buttons)
async function apply(removeAll) {
  if (saving || (!supported && !removeAll)) return
  saving = true
  for (const {input} of boxes) input.disabled = true
  const selected = boxes.filter(row => !removeAll && row.input.checked).map(row => row.origin)
  const dropped = [...granted].filter(origin => !selected.includes(origin))
  enable.disabled = disable.disabled = true
  try {
    // The request must be in the click's user gesture. Denial preserves existing access.
    const additions = selected.filter(origin => !scripting || !granted.has(origin))
    if (additions.length && !await chrome.permissions.request({permissions:['scripting'], origins:additions})) {
      status.textContent = 'Permission declined. Existing choices are unchanged.'
      return
    }
    if (dropped.length && !await chrome.permissions.remove({origins: dropped})) throw new Error()
    if (removeAll && scripting) {
      if (chrome.scripting?.getRegisteredContentScripts) {
        const registered = await chrome.scripting.getRegisteredContentScripts()
        const ids = registered.filter(s => s.id.startsWith('arrive-')).map(s => s.id)
        if (ids.length) await chrome.scripting.unregisterContentScripts({ids}).catch(() => {})
      }
      if (!await chrome.permissions.remove({permissions: ['scripting']})) throw new Error()
    }
    status.textContent = selected.length ? 'Sites updated. Reload a playing tab if needed.' : 'Browser music is off.'
  } catch {
    status.textContent = 'Could not update site access. Check Chrome’s extension settings.'
  } finally {
    saving = false
    await refresh()
  }
}
enable.addEventListener('click', () => apply(false))
disable.addEventListener('click', () => apply(true))
// A settings tab can remain open while site permissions change elsewhere.
chrome.permissions.onAdded.addListener(refresh)
chrome.permissions.onRemoved.addListener(refresh)
refresh()
