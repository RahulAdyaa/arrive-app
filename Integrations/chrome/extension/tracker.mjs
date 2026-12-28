const host = 'local.arrive.downloads'
const pollMS = 2000
const ackTimeoutMS = 6000
const revealMS = 15 * 60 * 1000
const graphemes = new Intl.Segmenter(undefined, { granularity: 'grapheme' })

// Only the last component of Chrome's filename is eligible. No URL fallback.
// Match the UI's 60 characters and the v1 limit of 128 Unicode scalars.
function displayName(filename) {
  if (typeof filename !== 'string' || /[\p{Cc}\p{Cs}\p{Bidi_Control}\p{Zl}\p{Zp}]/u.test(filename)) return
  const path = filename.trimStart().replaceAll('\\', '/').replace(/^[a-z]:\//i, '/')
  if (path.includes(':') || path.startsWith('//')) return
  const name = path.slice(path.lastIndexOf('/') + 1).trim()
  if (!name || /^\.+$/.test(name)) return
  const characters = Array.from(graphemes.segment(name), part => part.segment)
  if (characters.length <= 60 && [...name].length <= 128) return name

  const suffix = '…' + (name.match(/\.[a-z0-9]{1,12}$/i)?.[0] ?? '')
  let prefix = ''
  let remaining = 128 - suffix.length
  for (const character of characters.slice(0, 60 - suffix.length)) {
    remaining -= [...character].length
    if (remaining < 0) break
    prefix += character
  }
  if (prefix) return prefix + suffix
}

// Construct a new object by allowlist. Never spread a Chrome DownloadItem into
// a message or storage. Even Chrome's numeric ID stays in this worker.
function snapshot(item, row, now) {
  const eta = Date.parse(item.estimatedEndTime)
  const paused = item.paused === true
  const canResume = item.canResume === true
  const total = Number.isSafeInteger(item.totalBytes) && item.totalBytes > 0 ? item.totalBytes : -1
  const live = item.state === 'in_progress' && total > 0 && !paused && !canResume
  const frame = {
    v: 1, type: 'download', id: row.id, seq: row.seq,
    startedAt: row.startedAt, updatedAt: now, state: item.state,
    bytesReceived: Number.isSafeInteger(item.bytesReceived) && item.bytesReceived >= 0 ? item.bytesReceived : 0,
    totalBytes: total,
    eta: live && eta > now ? eta : null, paused, canResume,
    cancelled: item.state === 'interrupted' && item.error === 'USER_CANCELED',
    exists: item.exists === true
  }
  const fileName = displayName(item.filename)
  if (fileName) frame.fileName = fileName
  if (terminal(frame) && row.startedAt <= now) {
    const end = Date.parse(item.endTime)
    frame.endedAt = end >= row.startedAt && end <= now ? end : now
  }
  return frame
}

function terminal(frame) {
  return frame.state === 'complete' || (frame.state === 'interrupted' &&
    (frame.cancelled || (!frame.paused && !frame.canResume)))
}

export class DownloadTracker {
  constructor(api, journal, clock = globalThis) {
    this.api = api
    this.journal = journal
    this.clock = clock
    this.queue = Promise.resolve()
    this.pending = new Map() // browser ID -> persisted identity
    this.sent = new Map() // activity UUID -> awaiting ack
    this.reveals = new Map() // volatile, scoped to this native port
    this.backoff = 1000
    this.retryAt = 0
  }

  start() {
    // Register synchronously before the first IndexedDB or Chrome API await.
    // Waking a worker on profile startup also recovers jobs that finished
    // while the native app was offline, even if no new download starts.
    this.api.runtime.onStartup.addListener(() => this.enqueue(() => this.poll()))
    this.api.downloads.onCreated.addListener(item => {
      if (!item.incognito) this.enqueue(() => this.observe(item))
    })
    this.api.downloads.onChanged.addListener(change => {
      this.enqueue(async () => {
        if (change.exists?.current === false) this.revoke(change.id)
        if (this.pending.has(change.id)) await this.refresh(change.id)
        else if (change.state?.current === 'in_progress') {
          const [item] = await this.api.downloads.search({ id: change.id })
          if (item?.state === 'in_progress') await this.observe(item)
        }
      })
    })
    this.api.downloads.onErased.addListener(id => this.enqueue(() => this.forget(id)))
    this.enqueue(() => this.poll())
  }

  // Serialize Chrome callbacks with the journal. Errors never produce a
  // synthetic heartbeat, success or failure. The next poll rechecks Chrome.
  enqueue(action) {
    this.queue = this.queue.then(action).catch(() => {}).then(() => this.schedule())
  }

  expireReveals(now) {
    let next = Infinity
    for (const [id, row] of this.reveals) {
      if (row.expiresAt <= now) this.reveals.delete(id)
      else next = Math.min(next, row.expiresAt)
    }
    return next
  }

  schedule() {
    // One deadline timer. An idle port wakes only when a Reveal expires.
    // Incoming Chrome events must not postpone other downloads' heartbeats.
    const now = this.clock.Date.now()
    if (this.pending.size || !this.initialized) {
      this.pollAt ??= this.retryAt > now ? this.retryAt : now + pollMS
    } else {
      this.pollAt = undefined
    }
    const next = Math.min(this.pollAt ?? Infinity, this.expireReveals(now))
    if (next === Infinity) return this.disconnect()
    this.clock.clearTimeout(this.timer)
    this.timer = this.clock.setTimeout(() => {
      this.timer = undefined
      this.enqueue(() => {
        if (this.pollAt === undefined || this.pollAt > this.clock.Date.now()) return
        this.pollAt = undefined
        return this.poll()
      })
    }, Math.max(0, next - now))
  }

  async poll() {
    if (!this.initialized) {
      for (const row of await this.journal.load()) this.pending.set(row.downloadId, row)
      const active = await this.api.downloads.search({ state: 'in_progress', limit: 0 })
      for (const item of active) await this.remember(item)
      this.initialized = true
    }
    const now = this.clock.Date.now()
    if ([...this.sent.values()].some(({ frame }) => now - frame.updatedAt >= ackTimeoutMS)) {
      this.disconnect(true)
    }
    for (const id of this.pending.keys()) {
      // One rejected lookup must not starve other downloads' heartbeats.
      try { await this.refresh(id) } catch { /* retry on the next poll */ }
    }
  }

  async remember(item) {
    const startedAt = Date.parse(item.startTime)
    if (item.incognito || !Number.isFinite(startedAt) || this.pending.has(item.id)) return
    const row = { downloadId: item.id, id: crypto.randomUUID(), seq: 0, startedAt }
    this.pending.set(item.id, row)
    await this.journal.put(row)
  }

  async observe(item) {
    await this.remember(item)
    await this.refresh(item.id)
  }

  async refresh(id) {
    const row = this.pending.get(id)
    if (!row || this.clock.Date.now() < this.retryAt) return
    const flight = this.sent.get(row.id)
    if (flight) {
      flight.changed = true
      return
    }
    const channel = this.port
    const [item] = await this.api.downloads.search({ id })
    if (!item || item.incognito || item.id !== id || Date.parse(item.startTime) !== row.startedAt) {
      return this.forget(id)
    }
    if (!['in_progress', 'interrupted', 'complete'].includes(item.state)) return
    const observed = this.clock.Date.now()
    row.seq++
    await this.journal.put(row)
    // Never forward a pre-disconnect query on a new channel or turn slow
    // storage into a misleading fresh heartbeat.
    if (this.port !== channel || this.clock.Date.now() - observed >= ackTimeoutMS) return
    const frame = snapshot(item, row, observed)
    try {
      if (!this.port) this.connect()
      this.sent.set(row.id, { frame, row })
      this.port.postMessage(frame)
    } catch {
      this.disconnect(true)
    }
  }

  connect() {
    const port = this.api.runtime.connectNative(host)
    this.port = port
    port.onDisconnect.addListener(() => {
      void this.api.runtime.lastError
      if (port === this.port) this.disconnect(true)
    })
    port.onMessage.addListener(message => {
      if (message?.v !== 1 || port !== this.port) return
      if (message.type === 'ack') this.enqueue(() => this.acknowledge(port, message))
      if (message.type === 'invoke' && message.kind === 'revealInFinder') {
        // Clicks are best effort. Never queue them for a replacement port.
        this.reveal(port, message).catch(() => {})
      }
    })
  }

  disconnect(retry = false) {
    const port = this.port
    this.port = undefined
    this.sent.clear()
    this.reveals.clear()
    if (!this.pending.size && this.initialized) {
      this.clock.clearTimeout(this.timer)
      this.timer = undefined
    }
    port?.disconnect()
    if (retry && this.pending.size) {
      this.retryAt = this.clock.Date.now() + this.backoff
      this.backoff = Math.min(8000, this.backoff * 2)
    }
  }

  async acknowledge(port, message) {
    const flight = this.sent.get(message.id)
    if (port !== this.port || !flight || flight.frame.seq !== message.seq ||
        !['applied', 'ignored'].includes(message.result)) return
    this.sent.delete(message.id)
    this.backoff = 1000
    this.retryAt = 0
    const { frame, row } = flight
    if (!terminal(frame)) {
      if (flight.changed) await this.refresh(row.downloadId)
      return
    }
    const expiresAt = (frame.endedAt ?? frame.updatedAt) + revealMS
    if (frame.state === 'complete' && frame.exists && message.result === 'applied' &&
        expiresAt > this.clock.Date.now()) {
      this.expireReveals(this.clock.Date.now())
      this.reveals.set(row.id, { ...row, expiresAt })
      if (this.reveals.size > 128) this.reveals.delete(this.reveals.keys().next().value)
    }
    this.pending.delete(row.downloadId)
    await this.journal.remove(row.downloadId)
  }

  async reveal(port, message) {
    const row = this.reveals.get(message.id)
    if (!row || message.seq !== row.seq || this.clock.Date.now() >= row.expiresAt) return
    const [item] = await this.api.downloads.search({ id: row.downloadId })
    if (port !== this.port || this.reveals.get(row.id) !== row || this.clock.Date.now() >= row.expiresAt) return
    if (item?.id === row.downloadId && !item.incognito && item.exists && item.state === 'complete' &&
        Date.parse(item.startTime) === row.startedAt) {
      this.api.downloads.show(row.downloadId)
    } else {
      this.disconnect()
    }
  }

  revoke(id) {
    // v1 terminal records are immutable. Closing their port is the only way
    // to withdraw a now-invalid Reveal capability from Arrive.
    const sent = this.sent.get(this.pending.get(id)?.id)
    if ((sent?.frame.state === 'complete' && sent.frame.exists) ||
        [...this.reveals.values()].some(row => row.downloadId === id)) this.disconnect()
  }

  async forget(id) {
    this.revoke(id)
    const row = this.pending.get(id)
    if (!row) return
    this.sent.delete(row.id)
    this.pending.delete(id)
    await this.journal.remove(id)
  }
}
