import test from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { supportsBrowserMusic } from '../../Integrations/chrome/extension/media-support.mjs'
import { listenForMusic } from '../../Integrations/chrome/extension/media.mjs'
import { Budget, command, sample, transition, winner } from '../../Integrations/chrome/extension/media-state.mjs'
import { sites } from '../../Integrations/chrome/extension/sites.mjs'

const flush = () => new Promise(resolve => setImmediate(resolve))
function event() {
  const list = []
  return {addListener(fn) { list.push(fn) }, emit(...args) { for (const fn of list) fn(...args) }}
}
function port() {
  return {
    onMessage: event(), onDisconnect: event(), frames: [],
    disconnect() { this.closed = true },
    postMessage(msg) { assert.ok(!this.closed); this.frames.push(structuredClone(msg)) }
  }
}
const origin = site => 'https://' + sites[site]
const match = site => origin(site) + '/*'
const playing = () => ({state: 'playing', position: 0, title: 'B.A.L.L.O.O.N.', artist: 'mo.ri.no',
                        generation: crypto.randomUUID()})
const action = (frame, request = 1) => ({
  v: 1, source: 'chrome.media', type: 'command', id: frame.id, seq: frame.seq, request, action: frame.controls[0]
})

function session(t, access = Object.keys(sites)) {
  let now = 0
  const documents = new Map()
  const native = [], registrations = new Map(), injections = [], controls = []
  const granted = new Set(access.map(match))
  const api = {
    runtime: {
      id: 'test-extension', onConnect: event(),
      connectNative(name) {
        assert.equal(name, 'local.arrive.media')
        const link = port()
        native.push(link)
        return link
      }
    },
    permissions: {
      onAdded: event(), onRemoved: event(),
      async contains(query) {
        assert.deepEqual(query.permissions, ['scripting'])
        return granted.has(query.origins[0])
      }
    },
    scripting: {
      async getRegisteredContentScripts() { return [...registrations.values()] },
      async registerContentScripts(items) { for (const item of items) registrations.set(item.id, item) },
      async unregisterContentScripts({ids}) { for (const id of ids) registrations.delete(id) },
      async executeScript(details) { injections.push(details) }
    },
    tabs: {
      onRemoved: event(), onUpdated: event(),
      async get(id) { return documents.get(id).sender.tab },
      async query({url}) {
        return [...documents.values()].filter(p => p.sender.origin + '/*' === url).map(p => p.sender.tab)
      },
      async sendMessage(id, message, target) {
        const p = documents.get(id)
        assert.deepEqual(target, {documentId: p.sender.documentId})
        assert.equal(message.site, p.site)
        if (message.type === 'read') return p.read ? p.read() : structuredClone(p.sample)
        assert.equal(message.type, 'control')
        if (message.generation !== p.sample.generation) return 'stale'
        controls.push([id, message.action])
        if (p.control) return p.control()
        p.sample.state = message.action === 'play' ? 'playing' : 'paused'
        return 'ok'
      }
    }
  }
  const bridge = listenForMusic(api, {userAgent: 'Chrome/106.0'})
  bridge.now = () => now
  t.after(() => { for (const slot of bridge.slots.values()) bridge.drop(slot) })
  function tab(id, site = 'youtube', adjust = () => {}) {
    const p = port()
    const url = origin(site) + '/watch?v=private'
    p.sender = {id: api.runtime.id, frameId: 0, documentId: crypto.randomUUID(), documentLifecycle: 'active',
                url, origin: origin(site), tab: {id, incognito: false, url}}
    p.name = 'arrive-media-v1'
    p.sample = playing()
    p.site = site
    adjust(p.sender)
    documents.set(id, p)
    api.runtime.onConnect.emit(p)
    return p
  }
  async function tick(ms = 1000) {
    now += ms
    for (const p of documents.values()) if (p.sample.state === 'playing') p.sample.position += ms / 1000
    bridge.tick()
    await flush()
  }
  return {tab, tick, bridge, native, granted, controls, registrations, api, injections, setNow(x) { now = x }}
}

test('Chrome 105 skips the media worker entirely and 106 supports document targeting', () => {
  assert.equal(supportsBrowserMusic({userAgent: 'Chrome/106.0.0.0'}), true)
  assert.equal(supportsBrowserMusic({userAgentData: {brands: [{brand: 'Chromium', version: '106'}]}}), true)
  for (const browser of [{}, {userAgent: 'Chrome/105.0.0.0'}, {
    userAgent: 'Chrome/159', userAgentData: {brands: [{brand: 'Chromium', version: '105'}]}
  }]) {
    assert.equal(supportsBrowserMusic(browser), false)
    assert.equal(listenForMusic({}, browser), undefined)
  }
})

test('downloads keep their required permissions, key and Chrome minimum', () => {
  const manifest = JSON.parse(readFileSync(new URL('../../Integrations/chrome/extension/manifest.json', import.meta.url)))
  assert.deepEqual(manifest.permissions, ['downloads', 'nativeMessaging'])
  assert.equal(manifest.minimum_chrome_version, '105')
  assert.equal(manifest.incognito, 'not_allowed')
  assert.ok(!manifest.host_permissions && !manifest.content_scripts)
  assert.deepEqual(manifest.optional_permissions, ['scripting'])
  assert.deepEqual(manifest.optional_host_permissions, Object.keys(sites).map(match))
})

test('ungranted origins cannot activate a route, grant registers only the selected site, revoke clears it', async t => {
  const s = session(t, [])
  const denied = s.tab(1)
  await flush()
  assert.ok(denied.closed)
  assert.equal(s.registrations.size, 0)
  assert.equal(s.native.length, 0)
  s.granted.add(match('youtube'))
  s.api.permissions.onAdded.emit({origins: [match('youtube')]})
  await flush()
  const [registration] = [...s.registrations.values()]
  assert.equal(s.registrations.size, 1)
  assert.deepEqual(registration.matches, [match('youtube')])
  assert.equal(registration.world, 'ISOLATED')
  assert.equal(registration.allFrames, false)
  assert.deepEqual(s.injections.map(x => x.target), [{tabId: 1}])
  const doc = s.tab(1)
  await flush()
  await s.tick()
  const native = s.native[0]
  s.granted.clear()
  s.api.permissions.onRemoved.emit({origins: [match('youtube')]})
  await flush()
  assert.equal(s.registrations.size, 0)
  assert.equal(native.frames.at(-1).type, 'clear')
  assert.ok(doc.closed && native.closed)
  assert.equal(s.bridge.slots.size, 0)
})

test('reject forged, incognito, non-current and cross-origin senders before observing a page', async t => {
  const s = session(t)
  for (const change of [
    d => d.id = 'foreign', d => d.frameId = 2, d => d.documentId = undefined,
    d => d.documentLifecycle = 'cached', d => d.tab.incognito = true,
    d => d.origin = 'https://music.youtube.com', d => d.url = 'http://www.youtube.com/watch',
    d => d.url = 'https://www.youtube.com:5000/watch', d => d.tab.url = 'https://www.youtube.com.invalid/'
  ]) assert.ok(s.tab(1, 'youtube', change).closed)
  await flush()
  assert.equal(s.bridge.slots.size, 0)
  assert.equal(s.native.length, 0)
})

test('labels are NFC, bounded and independently filtered, with no URL or arbitrary data in frames', async t => {
  assert.equal(arriveMusicText(' e\u0301 '), 'é')
  for (const text of ['https://secret.invalid', 'WWW.example', 'A\u202eB', '\ud800', 'hi\nthere',
                       'x'.repeat(161), '🎵'.repeat(129), {}, ['x']]) assert.equal(arriveMusicText(text), undefined)
  assert.equal(arriveMusicText('mo.ri.no'), 'mo.ri.no')
  assert.equal(arriveMusicText('B.A.L.L.O.O.N.'), 'B.A.L.L.O.O.N.')
  for (const bad of [{artist: []}, {title: null}, {artwork: 'https://private'}, {position: true}]) {
    assert.throws(() => sample({...playing(), ...bad}))
  }
  const s = session(t)
  const doc = s.tab(43)
  doc.sample.title = 'https://private?q=123'
  await flush()
  await s.tick()
  const frame = s.native[0].frames[0]
  assert.deepEqual(frame, {v: 1, source: 'chrome.media', type: 'snapshot', id: frame.id, seq: 1,
    site: 'youtube', state: 'playing', ageMs: 1000, controls: ['pause'], artist: 'mo.ri.no'})
  assert.match(frame.id, /^[a-f0-9]{32}$/)
  assert.ok(!JSON.stringify(frame).includes('private'))
})

test('winner tracks starts, ties, uninterrupted track changes and fallback with the original age', async t => {
  const s = session(t)
  const a = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const first = link.frames[0]
  const b = s.tab(2, 'youtubeMusic')
  await flush()
  await s.tick(500)
  assert.deepEqual(link.frames, [first])
  await s.tick(500)
  const second = link.frames.at(-1)
  assert.equal(second.site, 'youtubeMusic')
  a.sample.generation = crypto.randomUUID()
  await s.tick()
  assert.equal(link.frames.at(-1).id, second.id)
  b.sample.state = 'paused'
  await s.tick()
  const fallback = link.frames.findLast(frame => frame.type === 'snapshot')
  assert.equal(fallback.site, 'youtube')
  assert.equal(fallback.ageMs, 4000)
  assert.notEqual(fallback.id, first.id)
  const older = {current: {state: 'playing', at: 1000, since: 0, eligible: true}}
  const other = {current: {...older.current}}
  assert.equal(winner([other, older], older, 1000), older)
})

test('a paused hidden player survives four minutes of worker polls and resumes only after advancement', async t => {
  const s = session(t)
  const doc = s.tab(1, 'youtubeMusic')
  await flush()
  await s.tick()
  const link = s.native[0]
  doc.sample.state = 'paused'
  await s.tick()
  for (let i = 0; i < 240; ++i) await s.tick()
  const paused = link.frames.at(-1)
  assert.equal(paused.ageMs, 240_000)
  assert.equal(paused.state, 'paused')
  assert.equal(link.frames.length, 122)
  link.onMessage.emit(action(paused))
  await flush()
  assert.deepEqual(s.controls, [[1, 'play']])
  assert.equal(link.frames.at(-1).status, 'ok')
  assert.ok(!link.closed)
  link.onMessage.emit(action(paused, 2))
  assert.equal(link.frames.at(-1).status, 'stale')
  await s.tick()
  assert.equal(s.native.length, 1)
  assert.equal(link.frames.filter(frame => frame.type === 'clear').length, 0)
  assert.equal(link.frames.at(-1).state, 'playing')
  assert.equal(link.frames.at(-1).id, paused.id)
  assert.equal(link.frames.at(-1).ageMs, 1000)
})

test('no initial paused cards, no stationary playback, no five-minute pause renewal', () => {
  const v = playing()
  const pause = {...v, state: 'paused'}
  assert.equal(transition(undefined, pause, 0), undefined)
  let current = transition(undefined, v, 0)
  current = transition(current, v, 1000)
  assert.equal(current.eligible, false)
  current = transition(current, {...v, position: 2}, 2000)
  current = transition(current, pause, 3000)
  for (let t = 4000; t < 303000; t += 1000) current = transition(current, pause, t)
  assert.equal(current.since, 3000)
  assert.equal(transition(current, pause, 303000), undefined)
})

test('busy is local, cannot qualify a new player or renew an expired pause', () => {
  const busy = sample({state: 'busy'})
  assert.throws(() => sample({state: 'busy', title: 'unsafe'}))
  assert.equal(transition(undefined, busy, 0), undefined)
  const track = playing()
  const candidate = transition(undefined, track, 0)
  assert.equal(transition(candidate, busy, 500), undefined)
  const paused = {...track, state: 'paused', since: 0, at: 299000, eligible: true}
  const held = transition(paused, busy, 299500)
  assert.equal(held.since, 0)
  assert.equal(transition(held, busy, 300000), undefined)
})

test('an older busy tab cannot displace newer playback or accept a delayed click', async t => {
  const s = session(t)
  const older = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const before = link.frames.at(-1)
  link.onMessage.emit(action(before))
  const track = older.sample
  older.sample = {state: 'busy'}
  older.onMessage.emit({type: 'changed'})
  await flush()
  assert.deepEqual(link.frames.at(-1).controls, [])
  s.tab(2, 'youtubeMusic')
  await flush()
  await s.tick()
  const newer = link.frames.at(-1)
  assert.equal(newer.site, 'youtubeMusic')
  older.sample = {...track, position: 0, generation: crypto.randomUUID()}
  older.onMessage.emit({type: 'changed'})
  await flush()
  assert.equal(link.frames.at(-1).id, newer.id)
  link.onMessage.emit(action(before, 2))
  await flush()
  assert.equal(link.frames.at(-1).status, 'stale')
  assert.deepEqual(s.controls, [])
})

test('round trips control only the bound document, reject duplicates, stale routes and unsupported actions', async t => {
  const s = session(t)
  s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const frame = link.frames.at(-1)
  const pause = action(frame)
  link.onMessage.emit({...pause, action: 'play'})
  link.onMessage.emit({...pause, request: 2, seq: 222})
  link.onMessage.emit({...pause, request: 3})
  await flush()
  assert.equal(link.frames.at(-1).state, 'paused')
  link.onMessage.emit({...pause, request: 3})
  assert.deepEqual(link.frames.filter(f => f.status).map(f => f.status), ['unsupported', 'stale', 'ok', 'stale'])
  assert.deepEqual(s.controls, [[1, 'pause']])
  assert.equal(link.frames.at(-1).type, 'result')
})

test('replaced documents, tab mute, closed tabs and revoked grants invalidate outstanding work', async t => {
  const s = session(t)
  const old = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  link.onMessage.emit(action(link.frames[0]))
  const next = s.tab(1)
  await flush()
  assert.ok(old.closed && link.closed)
  assert.deepEqual(s.controls, [])
  await s.tick()
  next.sender.tab.mutedInfo = {muted: true}
  s.api.tabs.onUpdated.emit(1, {mutedInfo: {muted: true}})
  assert.equal(s.native.at(-1).frames.at(-1).type, 'clear')
  await flush()
  next.sender.tab.mutedInfo = {muted: false}
  s.api.tabs.onUpdated.emit(1, {mutedInfo: {muted: false}})
  await flush()
  await s.tick()
  s.granted.clear()
  s.native.at(-1).onMessage.emit(action(s.native.at(-1).frames.at(-1)))
  await flush()
  assert.ok(next.closed)
  assert.deepEqual(s.controls, [])
})

test('late and frozen observations cannot publish cached snapshots, native loss clears paused state', async t => {
  const s = session(t)
  const doc = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  let resolve
  doc.read = () => new Promise(ok => { resolve = ok })
  await s.tick()
  s.setNow(2500)
  resolve({...doc.sample, position: 3})
  await flush()
  assert.equal(link.frames.length, 1)
  await s.tick()
  assert.equal(link.frames.at(-1).type, 'clear')
  doc.read = undefined
  await s.tick()
  await s.tick()
  const current = s.native.at(-1)
  doc.sample.state = 'paused'
  await s.tick()
  current.onDisconnect.emit()
  await s.tick()
  await s.tick()
  assert.equal(s.native.at(-1), current)
  assert.equal(s.bridge.slots.get(1).current, undefined)
})

test('sleep cannot revive a stale paused card even if the monotonic clock stood still', async t => {
  const s = session(t)
  const doc = s.tab(1)
  await flush()
  await s.tick()
  doc.sample.state = 'paused'
  await s.tick()
  const link = s.native[0]
  s.bridge.lastTick = Date.now() - 301000
  await s.tick()
  assert.ok(link.closed)
  assert.equal(s.native.length, 1)
  assert.equal(s.bridge.slots.get(1).current, undefined)
})

test('a stalled resume cannot turn into a playing snapshot or hold the old card indefinitely', async t => {
  const s = session(t)
  const doc = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  doc.sample.state = 'paused'
  await s.tick()
  const paused = link.frames.at(-1)
  link.onMessage.emit(action(paused))
  await flush()
  assert.ok(!link.closed)
  doc.read = () => ({...doc.sample, position: 1})
  await s.tick()
  assert.ok(link.closed)
  assert.equal(link.frames.at(-1).type, 'clear')
  assert.equal(link.frames.filter(f => f.state === 'playing').length, 1)
})

test('malformed commands and stale acknowledgments cannot dispatch a second control', async t => {
  const s = session(t)
  const doc = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const request = action(link.frames[0])
  let done
  doc.control = () => new Promise(resolve => { done = resolve })
  link.onMessage.emit(request)
  await flush()
  link.onMessage.emit({...request, request: 2})
  assert.equal(link.frames.at(-1).status, 'stale')
  s.setNow(3100)
  done('ok')
  await flush()
  assert.equal(link.frames.filter(f => f.status === 'ok').length, 0)
  assert.equal(s.controls.length, 1)
  s.api.tabs.onRemoved.emit(1)
  assert.ok(link.closed && doc.closed)
})

test('rate limits, strict command parsing, connection isolation and fresh reconnects', async t => {
  const bucket = new Budget(0)
  for (let n = 0; n < 10; ++n) assert.ok(bucket.take(0))
  assert.ok(!bucket.take(99))
  assert.ok(bucket.take(100))
  const s = session(t)
  s.tab(1)
  await flush()
  await s.tick()
  const first = s.native[0].frames[0]
  const valid = action(first)
  assert.ok(command(valid))
  for (const bad of [{seq: true}, {request: 1.5}, {id: 'x'.repeat(32)}, {source: 'other'}, {v: '1'},
                     {type: 'snapshot'}, {seq: 2147483648}, {url: 'https://private'}]) {
    assert.ok(!command({...valid, ...bad}))
  }
  s.native[0].onMessage.emit({...valid, token: 'private'})
  assert.ok(s.native[0].closed)
  assert.equal(s.bridge.slots.size, 1)
  await s.tick()
  assert.notEqual(s.native.at(-1).frames.at(-1).id, first.id)
  assert.equal(s.native.at(-1).frames.at(-1).seq, 1)
})

test('wake clears every tab before any can reconnect from a pre-sleep observation', async t => {
  const s = session(t)
  s.tab(1)
  s.tab(2, 'youtubeMusic')
  await flush()
  await s.tick()
  assert.ok([...s.bridge.slots.values()].every(slot => slot.current.eligible))
  assert.equal(s.native.length, 1)
  s.bridge.lastTick = Date.now() - 60000
  await s.tick(0)
  assert.ok(s.native[0].closed)
  assert.equal(s.native.length, 1)
  await s.tick(500)
  assert.equal(s.native.length, 1)
  await s.tick(500)
  assert.equal(s.native.length, 2)
  assert.equal(s.native[1].frames[0].ageMs, 1000)
})

test('a hung command cannot block a new winner or report a late result after replacement', async t => {
  const s = session(t)
  const first = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  let done
  first.control = () => new Promise(resolve => { done = resolve })
  link.onMessage.emit(action(link.frames[0]))
  await flush()
  s.tab(2, 'youtubeMusic')
  await flush()
  await s.tick()
  const next = link.frames.at(-1)
  assert.equal(next.site, 'youtubeMusic')
  link.onMessage.emit(action(next, 2))
  await flush()
  assert.deepEqual(s.controls, [[1, 'pause'], [2, 'pause']])
  done('ok')
  await flush()
  assert.deepEqual(link.frames.filter(f => f.type === 'result').map(f => [f.request, f.status]), [[2, 'ok']])
})

test('a queued command expires from the snapshot even before the first tick after wake', async t => {
  const s = session(t)
  s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const frame = link.frames[0]
  s.bridge.link.route.sentWall -= 60000
  s.bridge.lastTick -= 60000
  link.onMessage.emit(action(frame))
  await flush()
  assert.equal(link.frames.at(-1).status, 'stale')
  assert.deepEqual(s.controls, [])
})

test('reject dispatch two seconds after the snapshot, including time awaiting permission checks', async t => {
  const s = session(t)
  s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  const frame = link.frames[0]
  s.setNow(2950)
  link.onMessage.emit(action(frame))
  s.setNow(3000)
  await flush()
  assert.equal(link.frames.at(-1).status, 'stale')
  s.setNow(3500)
  link.onMessage.emit(action(frame, 2))
  await flush()
  assert.equal(link.frames.at(-1).status, 'stale')
  assert.deepEqual(s.controls, [])
})

test('a click just before the heartbeat can finish across it within its own response budget', async t => {
  const s = session(t)
  const doc = s.tab(1)
  await flush()
  await s.tick()
  const link = s.native[0]
  let done
  doc.control = () => new Promise(resolve => { done = resolve })
  s.setNow(2940)
  link.onMessage.emit(action(link.frames[0]))
  await flush()
  await s.tick(100)
  assert.equal(link.frames.at(-1).seq, 2)
  done('ok')
  await flush()
  assert.equal(link.frames.at(-1).status, 'ok')
  assert.deepEqual(s.controls, [[1, 'pause']])
})
