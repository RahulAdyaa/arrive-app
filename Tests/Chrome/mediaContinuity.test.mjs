import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { runInNewContext } from 'node:vm'
import { MediaBridge } from '../../Integrations/chrome/extension/media.mjs'
import { sites } from '../../Integrations/chrome/extension/sites.mjs'

const source = name => readFileSync(new URL('../../Integrations/chrome/extension/' + name, import.meta.url), 'utf8')
const flush = () => new Promise(resolve => setImmediate(resolve))
function event() {
  const listeners = new Set()
  return {
    addListener: fn => listeners.add(fn), removeListener: fn => listeners.delete(fn),
    emit(...args) { for (const fn of listeners) fn(...args) }
  }
}

// Run the real isolated reader and worker together. Drive only the DOM, the
// native port and the clock. In particular, never invoke the worker tick by hand.
async function player(t, {site = 'youtube', paused = false} = {}) {
  t.mock.timers.enable({apis: ['Date', 'setTimeout', 'setInterval']})
  const metadata = {title: 'First', artist: 'A'}
  const video = {
    currentTime: 30, currentSrc: 'blob:first', paused, playbackRate: 1, volume: 1, readyState: 4,
    closest() { return this }, matches() { return true },
    pause() { this.paused = true }, async play() { this.paused = false }
  }
  const listeners = new Map()
  const document = {
    addEventListener: (name, fn) => listeners.set(name, fn),
    querySelector(selector) {
      if (selector.includes('ad-showing')) return this.ad ? {} : null
      if (selector.endsWith('video.html5-main-video')) return video
      return null
    }
  }
  const origin = 'https://' + sites[site]
  const tab = {id: 1, url: origin + '/watch?v=abcdefghijk'}
  const id = 'test-extension'
  const sender = {id, tab, origin, url: tab.url, documentId: 'doc', documentLifecycle: 'active', frameId: 0}
  const worker = {sender, onMessage: event(), onDisconnect: event(), disconnect() {}}
  const page = {onDisconnect: event(), postMessage: message => worker.onMessage.emit(message)}
  const frames = []
  const hosts = []
  const calls = {permission: 0, tab: 0, read: 0, control: 0}
  const runtime = {
    id, onMessage: event(),
    connect({name}) {
      bridge.attach({...worker, name})
      return page
    },
    connectNative() {
      const host = {
        onMessage: event(), onDisconnect: event(), disconnect() { this.closed = true },
        postMessage(frame) { frames.push(structuredClone(frame)) }
      }
      hosts.push(host)
      return host
    }
  }
  const bridge = new MediaBridge({
    runtime,
    permissions: {async contains() { calls.permission++; return true }},
    tabs: {
      async get() { calls.tab++; return tab },
      sendMessage(_, message, target) {
        assert.equal(target.documentId, sender.documentId)
        calls[message.type]++
        return new Promise(resolve => runtime.onMessage.emit(message, {id}, resolve))
      }
    }
  }, () => Date.now())
  const window = Object.assign(new EventTarget(), {navigation: new EventTarget()})
  window.top = window
  let mutate
  const sandbox = {
    chrome: {runtime}, navigator: {mediaSession: {metadata}}, location: new URL(tab.url),
    URLSearchParams, TextEncoder, AbortController, queueMicrotask, crypto, Date, document, window,
    performance: {now: Date.now, timeOrigin: performance.timeOrigin},
    MutationObserver: class { constructor(fn) { mutate = fn } observe() {} disconnect() {} }
  }
  for (const script of ['media-text.js', 'media-page.js']) runInNewContext(source(script), sandbox)
  await flush()

  async function advance(ms) {
    while (ms > 0) {
      // Flush the reader's asynchronous reply before advancing to the next poll.
      const step = Math.min(ms, 1000 - Date.now() % 1000)
      if (!video.paused && !video.seeking && !video.ended && video.readyState >= 2) video.currentTime += step / 1000
      t.mock.timers.tick(step)
      await flush()
      ms -= step
    }
  }
  async function change(name, values) {
    Object.assign(video, values)
    listeners.get(name)({target: video})
    await flush()
  }
  async function advert() {
    document.ad = true
    mutate()
    await flush()
  }
  async function click(frame) {
    hosts[0].onMessage.emit({v: 1, source: 'chrome.media', type: 'command', request: 1,
      action: frame.controls[0], id: frame.id, seq: frame.seq})
    await flush()
    assert.equal(frames.at(-1).status, 'stale')
    assert.equal(calls.control, 0)
  }
  function current() {
    assert.equal(hosts.length, 1)
    assert.ok(!hosts[0].closed)
    assert.ok(!frames.some(f => f.type === 'clear'))
    return frames.findLast(f => f.type === 'snapshot')
  }
  if (!paused) {
    await advance(1000)
    assert.equal(current().state, 'playing')
  }
  return {advance, change, advert, click, current, frames, calls, hosts, metadata}
}

test('a 60-second seek with 300 ms of buffering keeps playback age and refuses clicks', async t => {
  const s = await player(t)
  const first = s.current()
  await s.change('seeking', {currentTime: 91, seeking: true, readyState: 1})
  assert.deepEqual(s.current().controls, [])
  assert.equal(s.current().id, first.id)
  await s.click(first)
  await s.advance(300)
  await s.change('seeked', {seeking: false, readyState: 4})
  assert.deepEqual(s.current().controls, ['pause'])
  assert.equal(s.current().ageMs, 1300)
  await s.advance(3000)
  assert.ok(s.current().ageMs >= 3000)
})

test('a buffered backwards seek and a loop to the start never drop the playing card', async t => {
  const s = await player(t)
  await s.change('seeking', {currentTime: 21, seeking: true})
  await s.change('seeked', {seeking: false})
  await s.advance(2000)
  assert.equal(s.current().ageMs, 3000)
  await s.change('playing', {currentTime: 0})
  await s.advance(2000)
  assert.equal(s.current().ageMs, 5000)
})

test('seeking while paused preserves the card and its original five-minute expiry', async t => {
  const s = await player(t)
  await s.change('pause', {paused: true})
  await s.advance(296000)
  const before = s.current()
  assert.equal(before.state, 'paused')
  await s.change('seeking', {seeking: true, currentTime: 20})
  assert.deepEqual(s.current().controls, [])
  await s.click(before)
  await s.advance(300)
  await s.change('seeked', {seeking: false})
  assert.deepEqual(s.current().controls, ['play'])
  assert.equal(s.current().ageMs, 296300)
  await s.advance(3500)
  assert.equal(s.current().state, 'paused')
  assert.ok(s.current().ageMs >= 298000)
  await s.advance(200)
  assert.equal(s.frames.at(-1).type, 'clear')
  assert.ok(s.hosts[0].closed)
})

test('the next Music song after 600 ms replaces the route without a gap or a new start', async t => {
  const s = await player(t, {site: 'youtubeMusic'})
  const first = s.current()
  await s.change('ended', {ended: true, paused: true})
  await s.change('loadstart', {currentSrc: 'blob:second', ended: false, readyState: 0})
  await s.advance(500)
  // The new player can have data and metadata before autoplay begins.
  s.metadata.title = 'Second'
  await s.change('pause', {currentTime: 0, paused: true, readyState: 2})
  await s.advance(100)
  assert.equal(s.current().title, first.title)
  assert.deepEqual(s.current().controls, [])
  await s.change('playing', {currentTime: 0.1, paused: false, readyState: 4})
  const next = s.current()
  assert.equal(next.title, 'Second')
  assert.equal(next.ageMs, 1600)
  assert.deepEqual(next.controls, ['pause'])
  assert.notEqual(next.id, first.id)
  assert.ok(s.frames.every(f => f.state === 'playing'))
  await s.click(first)
})

test('the end of a playlist clears the route after three seconds, even with repeated reads', async t => {
  const s = await player(t, {site: 'youtubeMusic'})
  await s.change('ended', {ended: true, paused: true})
  await s.advance(2999)
  s.current()
  await s.advance(1)
  assert.equal(s.frames.at(-1).type, 'clear')
  assert.ok(s.hosts[0].closed)
})

test('an ad between songs clears the route immediately', async t => {
  const s = await player(t, {site: 'youtubeMusic'})
  await s.change('ended', {ended: true, paused: true})
  s.current()
  await s.advert()
  assert.equal(s.frames.at(-1).type, 'clear')
  assert.ok(s.hosts[0].closed)
})

test('an idle tab uses nine Chrome calls per minute and wakes on a player event', async t => {
  const s = await player(t, {paused: true})
  const initial = {...s.calls}
  await s.advance(60000)
  const counts = Object.fromEntries(Object.entries(s.calls).map(([key, n]) => [key, n - initial[key]]))
  t.diagnostic('Idle Chrome calls in 60 seconds = ' + Object.values(counts).reduce((a, b) => a + b))
  assert.deepEqual(counts, {permission: 3, tab: 3, read: 3, control: 0})
  assert.equal(s.hosts.length, 0)
  await s.advance(12000)
  await s.change('playing', {paused: false})
  await s.advance(1000)
  assert.equal(s.current().state, 'playing')
  assert.equal(s.current().ageMs, 1000)
})
