import assert from 'node:assert/strict'
import test from 'node:test'
import { readFileSync } from 'node:fs'
import { sites } from '../../Integrations/chrome/extension/sites.mjs'

test('the extension action has no transient popup and uses a full-page options tab', () => {
  const manifest = JSON.parse(readFileSync(new URL('../../Integrations/chrome/extension/manifest.json', import.meta.url)))
  assert.equal(manifest.action.default_popup, undefined)
  assert.equal(manifest.options_page, 'music.html')
})

async function settings(t, version) {
  const original = Object.getOwnPropertyDescriptor(globalThis, 'navigator')
  Object.defineProperty(globalThis, 'navigator', {configurable: true, value: {
    userAgentData: {brands: [{brand: 'Chromium', version}]},
    userAgent: 'Chrome/' + version + '.0.0.0'
  }})
  const controls = Object.fromEntries(['enable', 'disable', 'status', ...Object.keys(sites)].map(key =>
    [key, {addEventListener(event, callback) { this[event] = callback }}]))
  const youtube = 'https://' + sites.youtube + '/*'
  const music = 'https://' + sites.youtubeMusic + '/*'
  const permissions = new Set(['downloads', 'nativeMessaging'])
  const origins = new Set()
  const requests = []
  const removed = []
  const dialog = {allowed: false}
  const listeners = {}
  const permissionEvent = key => ({addListener(listener) { listeners[key] = listener }})
  globalThis.document = {
    querySelector: selector => controls[selector.slice(1)],
    getElementById: key => controls[key]
  }
  globalThis.chrome = {
    permissions: {
      onAdded: permissionEvent('added'),
      onRemoved: permissionEvent('removed'),
      getAll: async () => ({permissions: [...permissions], origins: [...origins]}),
      async request(query) {
        requests.push(query)
        await dialog.pending
        if (!dialog.allowed) return false
        query.origins.forEach(origin => origins.add(origin))
        query.permissions.forEach(key => permissions.add(key))
        listeners.added(query)
        return true
      },
      async remove(query) {
        query.origins?.forEach(origin => origins.delete(origin))
        query.permissions?.forEach(key => permissions.delete(key))
        listeners.removed(query)
        return true
      }
    },
    scripting: {
      getRegisteredContentScripts: async () => [{id: 'arrive-youtubeMusic'}, {id: 'other'}],
      unregisterContentScripts: async ({ids}) => removed.push(...ids)
    }
  }
  t.after(() => {
    delete globalThis.document
    delete globalThis.chrome
    if (original) Object.defineProperty(globalThis, 'navigator', original)
    else delete globalThis.navigator
  })
  await import('../../Integrations/chrome/extension/music.mjs?version=' + version)
  return {controls, dialog, permissions, origins, listeners, requests, removed, youtube, music}
}

test('Chrome 105 can remove old site grants but cannot enable browser music', async t => {
  const {controls, permissions, origins, listeners, requests, youtube} = await settings(t, '105')
  assert.equal(controls.enable.disabled, true)
  assert.equal(controls.youtube.disabled, true)
  assert.equal(controls.youtubeMusic.disabled, true)
  assert.equal(controls.status.textContent, 'Browser music requires Chrome 106 or later. Downloads are still available.')
  permissions.add('scripting')
  origins.add(youtube)
  await listeners.added({origins: [youtube]})
  assert.equal(controls.disable.disabled, false)
  await controls.disable.click()
  assert.equal(origins.size, 0)
  assert.deepEqual([...permissions], ['downloads', 'nativeMessaging'])
  assert.equal(controls.enable.disabled, true)
  assert.equal(controls.disable.disabled, true)
  assert.equal(controls.youtube.disabled, true)
  assert.equal(requests.length, 0)
})

test('denial preserves existing music access and disabling music leaves downloads alone', async t => {
  const {controls, dialog, permissions, origins, listeners, requests, removed, youtube, music} = await settings(t, '106')
  assert.equal(controls.enable.disabled, true)
  assert.equal(controls.disable.disabled, true)
  assert.equal(requests.length, 0)

  const select = (key, checked) => {
    controls[key].checked = checked
    controls[key].change()
  }
  select('youtube', true)
  assert.equal(controls.enable.disabled, false)
  await controls.enable.click()
  assert.deepEqual(requests[0], {permissions: ['scripting'], origins: [youtube]})
  assert.equal(controls.youtube.checked, false)
  assert.equal(controls.disable.disabled, true)
  dialog.allowed = true
  select('youtube', true)
  await controls.enable.click()
  assert.deepEqual([...origins], [youtube])

  // Swap sites. Request the new permission before releasing the previous one.
  dialog.allowed = false
  select('youtube', false)
  select('youtubeMusic', true)
  await controls.enable.click()
  assert.deepEqual(requests.at(-1), {permissions: ['scripting'], origins: [music]})
  assert.deepEqual([...origins], [youtube])
  assert.equal(controls.youtube.checked, true)
  assert.equal(controls.youtubeMusic.checked, false)
  assert.match(controls.status.textContent, /declined/)

  dialog.allowed = true
  select('youtube', false)
  select('youtubeMusic', true)
  let resolve
  dialog.pending = new Promise(done => { resolve = done })
  const applying = controls.enable.click()
  assert.equal(controls.youtube.disabled, true)
  assert.equal(controls.youtubeMusic.disabled, true)
  assert.equal(controls.disable.disabled, true)
  assert.deepEqual([...origins], [youtube])
  resolve()
  await applying
  assert.equal(controls.youtube.disabled, false)
  assert.deepEqual([...origins], [music])

  // A settings tab can stay open through permission changes made elsewhere.
  origins.delete(music)
  await listeners.removed({origins: [music]})
  assert.equal(controls.youtubeMusic.checked, false)
  origins.add(music)
  await listeners.added({origins: [music]})
  assert.equal(controls.youtubeMusic.checked, true)
  await controls.disable.click()
  assert.deepEqual([...permissions], ['downloads', 'nativeMessaging'])
  assert.deepEqual(removed, ['arrive-youtubeMusic'])
  assert.equal(origins.size, 0)
  assert.equal(controls.disable.disabled, true)
})
