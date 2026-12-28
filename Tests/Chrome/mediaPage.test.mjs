import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { runInNewContext } from 'node:vm'
import { supportsBrowserMusic } from '../../Integrations/chrome/extension/media-support.mjs'
import { sites } from '../../Integrations/chrome/extension/sites.mjs'

const source = name => readFileSync(new URL('../../Integrations/chrome/extension/' + name, import.meta.url), 'utf8')
const flush = () => new Promise(resolve => setImmediate(resolve))

function reader(site) {
  const selector = (site === 'youtubeMusic' ? 'ytmusic-player' : '#movie_player') + ' video.html5-main-video'
  const page = {ad: false}
  const events = []
  const listeners = new Set()
  const navigation = new EventTarget()
  const window = Object.assign(new EventTarget(), {navigation})
  window.top = window
  const document = Object.assign(new EventTarget(), {
    querySelector(q) {
      return q === selector ? page.element : q.includes('ad-showing') && page.ad ? {} : null
    }
  })
  Object.defineProperty(document, 'title', {
    get() { throw new Error('Never inspect the page title') }
  })
  const metadata = {
    title: 'Cafe\u0301', artist: 'ta.lo.mi',
    get artwork() { throw new Error('Never inspect artwork') }
  }
  const commands = []
  const element = page.element = {
    currentTime: 20, currentSrc: 'blob:https://private.test/123', paused: false, playbackRate: 1, volume: 1,
    readyState: 4, closest() { return this },
    pause() { this.paused = true; commands.push('pause') },
    async play() { this.paused = false; commands.push('play') }
  }
  let disconnect
  const port = {
    onDisconnect: {addListener(fn) { disconnect = fn }},
    postMessage(msg) { events.push(msg) },
    disconnect() {}
  }
  const runtime = {
    id: 'extension',
    connect({name}) { assert.equal(name, 'arrive-media-v1'); return port },
    onMessage: { addListener(fn) { listeners.add(fn) }, removeListener(fn) { listeners.delete(fn) } }
  }
  const location = {pathname: '/watch'}
  const sandbox = {chrome: {runtime}, navigator: {mediaSession: {metadata}}, location,
    URLSearchParams, TextEncoder, AbortController, queueMicrotask, crypto, performance, MutationObserver: class { observe() {} disconnect() {} },
    document, window}
  // The worker can inject an open tab just as a persistent script is loading.
  for (let i = 0; i < 2; ++i) {
    runInNewContext(source('media-text.js'), sandbox)
    runInNewContext(source('media-page.js'), sandbox)
  }
  assert.equal(listeners.size, 1)
  async function send(msg, sender = {id: 'extension'}) {
    for (const receive of listeners) {
      let response
      const async = receive({...msg, site}, sender, value => { response = value })
      if (async) await flush()
      return response
    }
  }
  const read = () => send({type: 'read'})
  const control = (generation, action = 'pause', expires = Date.now() + 2000,
                   expiresMono = performance.timeOrigin + performance.now() + 2000) =>
    send({type: 'control', action, generation, expires, expiresMono})
  return {read, control, commands, element, metadata, page, location, navigation, send, disconnect, events}
}

for (const site of Object.keys(sites)) {
  test(site + ' uses only the primary player and filtered Media Session labels', async () => {
    const r = reader(site)
    const sample = await r.read()
    assert.deepEqual(Object.keys(sample).sort(), ['artist', 'generation', 'position', 'state', 'title'])
    assert.equal(sample.title, 'Café')
    assert.equal(sample.artist, 'ta.lo.mi')
    assert.equal(sample.state, 'playing')
    assert.equal(await r.control(sample.generation), 'ok')
    assert.equal((await r.read()).state, 'paused')
    assert.equal(await r.control(sample.generation), 'stale')
    assert.equal(await r.control(sample.generation, 'play'), 'ok')
    assert.deepEqual(r.commands, ['pause', 'play'])
    r.metadata.artist = 'www.private.test'
    assert.equal((await r.read()).artist, undefined)
    assert.equal((await r.read()).title, 'Café')
    assert.ok(!JSON.stringify(sample).includes('private'))
  })

  test(site + ' keeps a paused video on a same-entry timestamp update, but invalidates a new video', async () => {
    const r = reader(site)
    r.navigation.currentEntry = {key: 'initial'}
    r.location.search = '?v=abcdefghijk'
    const sample = await r.read()
    assert.equal(await r.control(sample.generation), 'ok')
    r.location.search = '?v=abcdefghijk&t=5s'
    r.navigation.dispatchEvent(new Event('currententrychange'))
    const paused = await r.read()
    assert.equal(paused.generation, sample.generation)
    assert.equal(paused.state, 'paused')
    assert.ok(!JSON.stringify(paused).includes('abcdefghijk'))
    r.location.search = '?v=lmnopqrstuv'
    r.navigation.dispatchEvent(new Event('currententrychange'))
    assert.equal(await r.control(sample.generation, 'play'), 'stale')
    const next = await r.read()
    r.navigation.currentEntry = {key: 'another'}
    r.navigation.dispatchEvent(new Event('currententrychange'))
    assert.equal(await r.control(next.generation, 'play'), 'stale')
  })

  test(site + ' stops on navigation, mute, adverts, player replacement and stale commands', async () => {
    const r = reader(site)
    let sample = await r.read()
    assert.equal(await r.control(sample.generation, 'pause', Date.now() - 1), 'stale')
    assert.equal(await r.control(sample.generation, 'pause', Date.now() + 1500,
                                 performance.timeOrigin + performance.now() - 1), 'stale')
    const msg = {type: 'control', generation: sample.generation, action: 'pause', expires: Date.now() + 2000}
    assert.equal(await r.send(msg, {id: 'attacker'}), undefined)
    assert.equal(await r.send(msg, {id: 'extension', tab: {id: 42}}), undefined)
    for (const change of [
      () => { r.page.element = {...r.page.element} },
      () => { r.page.element.currentSrc = 'blob:other' },
      () => { r.metadata.title = 'Next' },
      () => r.navigation.dispatchEvent(new Event('currententrychange'))
    ]) {
      change()
      assert.equal(await r.control(sample.generation), 'stale')
      const next = await r.read()
      assert.notEqual(next.generation, sample.generation)
      sample = next
    }
    for (const [key, bad] of Object.entries({muted: true, volume: 0, readyState: 1, playbackRate: 0,
                                           ended: true, seeking: true, error: {}, currentTime: NaN})) {
      const old = r.page.element[key]
      r.page.element[key] = bad
      const busy = ['readyState', 'ended', 'seeking'].includes(key)
      assert.equal((await r.read()).state, busy ? 'busy' : 'none')
      if (busy) assert.equal(await r.control(sample.generation), 'stale')
      r.page.element[key] = old
    }
    r.page.ad = true
    assert.equal((await r.read()).state, 'none')
    r.page.ad = false
    if (site === 'youtube') {
      r.location.pathname = '/feed'
      assert.equal((await r.read()).state, 'none')
    }
    assert.deepEqual(r.commands, [])
    assert.deepEqual(Object.keys(r.events[0]), ['type'])
    r.disconnect()
    assert.equal(await r.read(), undefined)
  })
}

test('options require a click and preserve existing grants on denial, then remove selected access only', async () => {
  const elements = {}
  for (const id of ['enable', 'disable', 'status', ...Object.keys(sites)]) {
    elements[id] = {addEventListener(name, fn) { this[name] = fn }}
  }
  const document = {getElementById: id => elements[id], querySelector: q => elements[q.slice(1)]}
  const calls = []
  const origin = site => 'https://' + sites[site] + '/*'
  const grants = {permissions: ['scripting', 'downloads', 'nativeMessaging'], origins: [origin('youtube')]}
  let grant = false
  const permissions = {
    onAdded: {addListener() {}}, onRemoved: {addListener() {}},
    async getAll() { return structuredClone(grants) },
    async request(request) {
      calls.push('request')
      if (grant) grants.origins = [...new Set([...grants.origins, ...request.origins])]
      return grant
    },
    async remove(request) {
      calls.push('remove')
      grants.origins = grants.origins.filter(o => !request.origins?.includes(o))
      grants.permissions = grants.permissions.filter(p => !request.permissions?.includes(p))
      return true
    }
  }
  runInNewContext(source('music.mjs').replace(/^import .*$/gm, ''),
    {sites, supportsBrowserMusic: () => supportsBrowserMusic({userAgent: 'Chrome/106'}),
      document, chrome: {permissions}})
  await flush()
  assert.deepEqual(calls, [])
  assert.ok(elements.youtube.checked && !elements.youtubeMusic.checked)
  elements.youtubeMusic.checked = true
  await elements.enable.click()
  assert.deepEqual(calls, ['request'])
  assert.ok(elements.youtube.checked && !elements.youtubeMusic.checked)
  grant = true
  elements.youtubeMusic.checked = true
  await elements.enable.click()
  assert.ok(elements.youtube.checked && elements.youtubeMusic.checked)
  elements.youtube.checked = false
  await elements.enable.click()
  assert.deepEqual(grants.origins, [origin('youtubeMusic')])
  assert.deepEqual(calls, ['request', 'request', 'remove'])
  await elements.disable.click()
  assert.deepEqual(grants.origins, [])
  assert.deepEqual(grants.permissions, ['downloads', 'nativeMessaging'])
})
