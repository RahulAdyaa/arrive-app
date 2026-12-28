import { DownloadTracker } from './tracker.mjs'
import { listenForMusic } from './media.mjs'

// Keep only in-flight identities across worker restarts. Reserve each sequence
// before publication, so a worker crash can leave a gap but never reuse a seq.
let database
async function transaction(mode, operation) {
  database ??= new Promise((resolve, reject) => {
    const request = indexedDB.open('arrive-downloads', 1)
    request.onupgradeneeded = () => request.result.createObjectStore('pending', { keyPath: 'downloadId' })
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => { database = undefined; reject(request.error) }
  })
  const db = await database
  return new Promise((resolve, reject) => {
    const tx = db.transaction('pending', mode)
    const request = operation(tx.objectStore('pending'))
    tx.oncomplete = () => resolve(request.result)
    tx.onabort = () => reject(tx.error)
  })
}

new DownloadTracker(chrome, {
  load: () => transaction('readonly', store => store.getAll()),
  put: row => transaction('readwrite', store => store.put(row)),
  remove: id => transaction('readwrite', store => store.delete(id))
}).start()

// Keep the site selection alive when a permission dialog takes focus.
chrome.action.onClicked.addListener(() => chrome.runtime.openOptionsPage())

// Media has its own permissions, ephemeral state and native messaging port.
listenForMusic(chrome)
