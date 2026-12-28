import { sites } from './sites.mjs'
import { supportsBrowserMusic } from './media-support.mjs'
import { Budget, busyLimit, command, maxCounter, sample, transition, winner } from './media-state.mjs'

const origins = Object.keys(sites).map(site => [site, 'https://' + sites[site]])
const files = ['media-text.js', 'media-page.js']
const header = {v: 1, source: 'chrome.media'}
const grants = origin => ({permissions: ['scripting'], origins: [origin + '/*']})
const fresh = (now, start) => now - start < 500
const id = () => Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, '0')).join('')

// There is no command timestamp on the native wire. The exact snapshot
// bounds how old an action can be, even after a sleep or delayed IPC.
function actionable(route, now) {
  const elapsed = now - route.sent
  const wall = Date.now() - route.sentWall
  return elapsed >= 0 && elapsed < 2000 && wall >= 0 && wall < 2000
}

function matches(url, origin) {
  try {
    const u = new URL(url)
    return u.protocol === 'https:' && u.origin === origin && !u.username && !u.password
  } catch { return false }
}

function validTab(tab, origin) {
  return tab && !tab.incognito && !tab.discarded && !tab.frozen &&
    !tab.mutedInfo?.muted && !tab.pendingUrl && matches(tab.url, origin)
}

function disconnect(port) {
  try { port.disconnect() } catch {}
}

// One ephemeral slot per top-frame document. A runtime port tells us when
// it disappears. Every request targets its document ID, never just a tab.
export class MediaBridge {
  constructor(api, clock = () => performance.now()) {
    this.api = api
    this.now = clock
    this.slots = new Map()
    this.backoff = 1000
    this.retryAt = 0
  }

  attach(port) {
    if (port.name !== 'arrive-media-v1') return
    const sender = port.sender
    const pair = origins.find(([, origin]) => origin === sender?.origin && matches(sender.url, origin))
    if (!pair || sender.id !== this.api.runtime.id || sender.frameId !== 0 ||
        sender.documentLifecycle !== 'active' || !sender.documentId ||
        !Number.isInteger(sender.tab?.id) || sender.tab.id < 0 || sender.tab.incognito ||
        !matches(sender.tab.url, sender.origin)) {
      disconnect(port)
      return
    }
    const [site, origin] = pair
    const tab = sender.tab.id
    const slot = {tab, site, origin, documentId: sender.documentId, port, revision: 0}
    const previous = this.slots.get(tab)
    this.slots.set(tab, slot)
    if (previous) this.drop(previous)
    port.onDisconnect.addListener(() => {
      void this.api.runtime.lastError
      this.drop(slot)
    })
    port.onMessage.addListener(msg => {
      if (msg?.type !== 'changed' || Object.keys(msg).length !== 1) return this.drop(slot)
      this.schedule(true)
      if (slot.read !== undefined) slot.changed = true
      else this.poll(slot)
    })
    this.schedule()
    this.poll(slot)
  }

  // Idle documents still notify the worker on playback changes. A slow
  // fallback read also catches an element replacement without an event.
  schedule(waking = false) {
    const active = waking || this.link || [...this.slots.values()].some(s => s.current)
    const interval = this.slots.size === 0 ? 0 : active ? 1000 : 20_000
    if (interval === this.interval) return
    clearInterval(this.timer)
    this.interval = interval
    this.lastTick = Date.now()
    this.timer = interval ? setInterval(() => this.tick(), interval) : undefined
  }

  drop(slot) {
    if (!slot || slot.closed) return
    slot.closed = true
    if (this.slots.get(slot.tab) === slot) this.slots.delete(slot.tab)
    this.invalidate(slot)
    disconnect(slot.port)
  }

  resetSlot(slot) {
    slot.revision++
    slot.current = undefined
    slot.read = undefined
    slot.changed = false
    clearTimeout(slot.confirm)
    clearTimeout(slot.expireBusy)
    slot.expireBusy = undefined
  }

  invalidate(slot) {
    this.resetSlot(slot)
    this.publish()
  }

  tick() {
    // On macOS performance.now() can stop during sleep. A long gap on the
    // wall clock must not revive a previously paused route on wake.
    const wall = Date.now()
    if (wall - this.lastTick >= this.interval + 3000 || wall < this.lastTick) {
      this.close(this.link, false)
      // No candidate is valid until every document has forgotten its old
      // observation. Publishing between slots could revive the next tab.
      for (const slot of this.slots.values()) this.resetSlot(slot)
    }
    this.lastTick = wall
    for (const slot of this.slots.values()) {
      if (slot.current && this.now() - slot.current.at >= 2400) this.invalidate(slot)
      this.poll(slot)
    }
    this.publish()
  }

  async permitted(slot) {
    const [granted, tab] = await Promise.all([
      this.api.permissions.contains(grants(slot.origin)), this.api.tabs.get(slot.tab)
    ])
    if (!granted) this.drop(slot)
    return !slot.closed && validTab(tab, slot.origin)
  }

  async poll(slot) {
    if (slot.closed || (slot.read !== undefined && fresh(this.now(), slot.read))) return
    const revision = ++slot.revision
    const start = slot.read = this.now()
    try {
      const permitted = await this.permitted(slot)
      if (revision !== slot.revision) return
      if (!permitted) { this.invalidate(slot); return }
      const result = await this.api.tabs.sendMessage(slot.tab, {type: 'read', site: slot.site},
        {documentId: slot.documentId})
      if (revision !== slot.revision || !fresh(this.now(), start)) return
      slot.current = transition(slot.current, sample(result), start)
      const s = slot.current
      // Expire on the original deadline even when repeated busy readings
      // arrive between ticks. The socket still has its own four-second limit.
      if (s?.busySince === undefined) {
        clearTimeout(slot.expireBusy)
        slot.expireBusy = undefined
      } else if (slot.expireBusy === undefined) {
        const until = s.state === 'paused' ? Math.min(s.since + 300_000, s.busySince + busyLimit)
                                           : s.busySince + busyLimit
        slot.expireBusy = setTimeout(() => this.invalidate(slot), Math.max(0, until - this.now()))
      }
      clearTimeout(slot.confirm)
      if (s?.state === 'playing' && !s.eligible && start - s.since >= 700 && start - s.since < 1000) {
        // Avoid waiting two full ticks when the scheduler fires just early.
        slot.confirm = setTimeout(() => this.poll(slot), 1010 - (start - s.since))
      }
      this.publish()
    } catch {
      if (revision === slot.revision) this.drop(slot)
    } finally {
      if (revision === slot.revision) {
        slot.read = undefined
        if (slot.changed) {
          slot.changed = false
          this.poll(slot)
        }
      }
    }
  }

  connect(now) {
    if (now < this.retryAt) return
    try {
      const port = this.api.runtime.connectNative('local.arrive.media')
      const link = this.link = {port, seq: 0, request: 0, incoming: new Budget(now), outgoing: new Budget(now)}
      port.onMessage.addListener(msg => this.receive(link, msg))
      port.onDisconnect.addListener(() => {
        void this.api.runtime.lastError
        this.close(link, true)
      })
      return link
    } catch { this.retry() }
  }

  retry() {
    this.retryAt = this.now() + this.backoff
    this.backoff = Math.min(30_000, this.backoff * 2)
  }

  cancelPending(link) {
    if (!link.pending) return
    clearTimeout(link.pending.timeout)
    link.pending = undefined
  }

  close(link, failed) {
    if (!link || link !== this.link) return
    this.link = undefined
    this.cancelPending(link)
    if (failed) {
      this.retry()
      for (const slot of this.slots.values()) {
        if (slot.current?.state === 'paused') slot.current = undefined
      }
    }
    disconnect(link.port)
    this.schedule()
  }

  send(link, frame) {
    if (link !== this.link) return
    if (link.outgoing.take(this.now())) {
      try {
        link.port.postMessage({...header, ...frame})
        return
      } catch {}
    }
    this.close(link, true)
  }

  publish() {
    this.schedule()
    const now = this.now()
    const route = this.link?.route
    const slot = winner(this.slots.values(), route?.slot, now)
    const current = slot?.current
    const resuming = route?.slot.current
    if (route?.state === 'paused' && resuming?.pauseSince !== undefined &&
        resuming.generation === route.generation && now - resuming.since < 2200 &&
        now - resuming.pauseSince < 300_000 && now - route.sent < 4000 &&
        (!current || (current.state === 'paused' && current.since <= resuming.pauseSince))) return
    const same = route && route.slot === slot && route.generation === current?.generation
    // The previous command belongs to its original route. Detach its
    // completion before clearing the route or publishing the next winner.
    const busy = current?.busySince !== undefined
    if (route && (!same || busy)) this.cancelPending(this.link)
    if (!current || !fresh(now, current.at)) {
      if (route && !same) {
        const link = this.link
        link.route = undefined
        this.send(link, {type: 'clear', seq: ++link.seq, id: route.id})
      }
      if (!current) this.close(this.link, false)
      else if (!same) this.poll(slot)
      return
    }
    // A disconnected host cannot reacquire a paused card by replaying it.
    if (!this.link && current.state === 'paused') return
    const link = this.link || this.connect(now)
    if (!link) return
    if (link.seq >= maxCounter - 1) return this.close(link, true)
    // One read-only snapshot covers the gap even if it starts just before
    // a heartbeat. Do not extend it. Restore controls on the first good read.
    if (same && route.state === current.state && route.busy === busy &&
        (busy || now - route.sent < 1800 || (link.pending?.checking && actionable(route, now)))) return
    if (link.seq) this.backoff = 1000
    const action = current.state === 'playing' ? 'pause' : 'play'
    const next = {slot, generation: current.generation, state: current.state, action, busy,
                  sent: now, sentWall: Date.now(), seq: ++link.seq, id: same ? route.id : id()}
    link.route = next
    const frame = {type: 'snapshot', id: next.id, seq: next.seq, site: slot.site,
                   state: next.state, controls: busy ? [] : [action], ageMs: Math.min(86_400_000, Math.floor(now - current.since))}
    if (current.title) frame.title = current.title
    if (current.artist) frame.artist = current.artist
    this.send(link, frame)
  }

  async receive(link, msg) {
    if (link !== this.link) return
    const now = this.now()
    if (!link.incoming.take(now) || !command(msg)) return this.close(link, true)
    const result = status => this.send(link, {type: 'result', id: msg.id, seq: msg.seq, request: msg.request, status})
    if (msg.request <= link.request) return result('stale')
    link.request = msg.request
    const route = link.route
    if (link.pending || !route || route.busy || route.id !== msg.id || route.seq !== msg.seq ||
        !route.slot.current?.eligible || route.slot.current.state !== route.state ||
        !actionable(route, now)) return result('stale')
    if (msg.action !== route.action) return result('unsupported')
    const {slot} = route
    const replyBy = Date.now() + 2000
    const pending = link.pending = {checking: true}
    pending.timeout = setTimeout(() => {
      if (link.pending === pending) link.pending = undefined
    }, 2000)
    let status = 'stale'
    try {
      if (await this.permitted(slot) && this.link === link && link.pending === pending &&
          link.route === route && actionable(route, this.now())) {
        pending.checking = false
        // Only this internal message carries deadlines. Worker and document
        // have distinct time origins, so compare absolute monotonic stamps.
        status = await this.api.tabs.sendMessage(slot.tab, {type: 'control', action: msg.action,
          site: slot.site, generation: route.generation, expires: route.sentWall + 2000,
          expiresMono: performance.timeOrigin + route.sent + 2000}, {documentId: slot.documentId})
        if (!['ok', 'unsupported', 'failed', 'stale'].includes(status)) status = 'failed'
      }
    } catch { status = 'failed' }
    if (link !== this.link || link.pending !== pending) return
    this.cancelPending(link)
    if (this.now() - now >= 2000 || Date.now() >= replyBy) return
    result(status)
    if (status === 'ok') this.poll(slot)
  }
}

// Dynamic registrations belong only to granted origins. Reconcile the
// persisted Chrome registrations on worker startup and each permission change.
async function register(api) {
  if (!api.scripting?.getRegisteredContentScripts) return
  const registered = await api.scripting.getRegisteredContentScripts()
  for (const [site, origin] of origins) {
    const key = 'arrive-' + site
    const present = registered.some(item => item.id === key)
    if (!await api.permissions.contains(grants(origin))) {
      if (present) await api.scripting.unregisterContentScripts({ids: [key]})
      continue
    }
    if (!present) await api.scripting.registerContentScripts([{
      id: key, matches: [origin + '/*'], js: files, allFrames: false, world: 'ISOLATED', runAt: 'document_idle'
    }])
    const tabs = await api.tabs.query({url: origin + '/*'})
    for (const tab of tabs) {
      if (tab.incognito || !matches(tab.url, origin)) continue
      // Already-open tabs otherwise wait until navigation for dynamic registration.
      await api.scripting.executeScript({target: {tabId: tab.id}, files, world: 'ISOLATED'}).catch(() => {})
    }
  }
}

export function listenForMusic(api, browser = globalThis.navigator) {
  if (!supportsBrowserMusic(browser)) return
  const bridge = new MediaBridge(api)
  api.runtime.onConnect.addListener(port => bridge.attach(port))
  api.tabs.onRemoved.addListener(tab => bridge.drop(bridge.slots.get(tab)))
  api.tabs.onUpdated.addListener((tab, change, info) => {
    const slot = bridge.slots.get(tab)
    if (!slot) {
      // Restoring a page from the back/forward cache can bypass automatic
      // content-script injection. Only inspect the URLs already permitted.
      if (change.status === 'complete' && info && !info.incognito &&
          origins.some(([, origin]) => matches(info.url, origin))) sync()
      return
    }
    if (change.discarded || (change.url && !matches(change.url, slot.origin))) return bridge.drop(slot)
    if (change.mutedInfo || 'frozen' in change) bridge.invalidate(slot)
    if (change.mutedInfo || change.status || change.url || 'frozen' in change) bridge.poll(slot)
  })
  let pending = Promise.resolve()
  const sync = () => { pending = pending.then(() => register(api)).catch(() => {}) }
  api.permissions.onRemoved.addListener(removed => {
    for (const slot of bridge.slots.values()) {
      if (removed.permissions?.includes('scripting') || removed.origins?.includes(slot.origin + '/*')) bridge.drop(slot)
    }
    sync()
  })
  api.permissions.onAdded.addListener(sync)
  sync()
  return bridge
}
