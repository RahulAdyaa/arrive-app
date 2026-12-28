import test from 'node:test'
import assert from 'node:assert/strict'
import { DownloadTracker } from '../../Integrations/chrome/extension/tracker.mjs'

function event() {
  const listeners = []
  return {
    addListener(fn) { listeners.push(fn) },
    emit(value) { listeners.forEach(fn => fn(value)) }
  }
}

function download(id, overrides = {}) {
  return {
    id, state: 'in_progress', startTime: '2026-12-20T12:00:00Z',
    estimatedEndTime: '2026-12-20T12:01:00Z', bytesReceived: 10, totalBytes: 100,
    paused: false, canResume: false, exists: true, incognito: false,
    filename: '/Users/private/report.csv', url: 'https://private.test/path',
    finalUrl: 'https://private.test/secret', referrer: 'https://private.test',
    ...overrides
  }
}

function fixture(items = [], entries = []) {
  const rows = new Map(entries.map(row => [row.downloadId, structuredClone(row)]))
  const downloads = new Map(items.map(item => [item.id, item]))
  const shown = [], searches = [], ports = []
  let now = Date.parse('2026-12-20T12:00:01Z')
  let timer
  const clock = {
    Date: { now: () => now },
    setTimeout(fn, ms) { assert.ok(!timer); return timer = { fn, ms } },
    clearTimeout(value) { if (timer === value) timer = undefined }
  }
  const api = {
    downloads: {
      onCreated: event(), onChanged: event(), onErased: event(),
      async search(query) {
        searches.push(query)
        if ('id' in query) return downloads.has(query.id) ? [downloads.get(query.id)] : []
        assert.deepEqual(query, { state: 'in_progress', limit: 0 })
        return [...downloads.values()].filter(item => item.state === 'in_progress')
      },
      show(id) { shown.push(id) }
    },
    runtime: {
      onStartup: event(), onInstalled: event(),
      connectNative(name) {
        assert.equal(name, 'local.arrive.downloads')
        const port = {
          onDisconnect: event(), onMessage: event(), frames: [],
          disconnect() { this.closed = true },
          postMessage(frame) {
            assert.ok(!this.closed)
            assert.equal([...rows.values()].find(row => row.id === frame.id)?.seq, frame.seq)
            this.frames.push(structuredClone(frame))
          }
        }
        ports.push(port)
        return port
      }
    }
  }
  const tracker = new DownloadTracker(api, {
    async load() { return structuredClone([...rows.values()]) },
    async put(row) { rows.set(row.downloadId, structuredClone(row)) },
    async remove(id) { rows.delete(id) }
  }, clock)
  const flush = async () => {
    await tracker.queue
    await new Promise(resolve => setImmediate(resolve))
  }
  tracker.start()
  return {
    api, tracker, rows, downloads, shown, ports, searches, flush,
    get port() { return ports.at(-1) },
    get timer() { return timer },
    elapse(ms) { now += ms },
    async tick(delay) {
      const tick = timer
      assert.ok(tick)
      timer = undefined
      now += delay ?? tick.ms
      tick.fn()
      await flush()
    },
    async change(id, values) {
      Object.assign(downloads.get(id), values)
      api.downloads.onChanged.emit({ id, state: { current: downloads.get(id).state } })
      await flush()
    },
    async ack(frame, result = 'applied') {
      this.port.onMessage.emit({ v: 1, type: 'ack', id: frame.id, seq: frame.seq, result })
      await flush()
    },
    async invoke(frame, changes = {}, port = this.port) {
      port.onMessage.emit({ v: 1, type: 'invoke', kind: 'revealInFinder', id: frame.id, seq: frame.seq, ...changes })
      await flush()
    }
  }
}

test('only active non-private transfers are discovered, the basename is sent but never journaled', async () => {
  const f = fixture([download(91), download(92, { incognito: true }), download(93, { state: 'complete' })])
  await f.flush()
  const [first] = f.port.frames
  assert.deepEqual([...f.rows.keys()], [91])
  assert.match(first.id, /^[a-f\d]{8}-[a-f\d]{4}-4[a-f\d]{3}-[89ab][a-f\d]{3}-[a-f\d]{12}$/)
  assert.deepEqual(first, {
    v: 1, type: 'download', id: first.id, seq: 1, state: 'in_progress',
    startedAt: Date.parse('2026-12-20T12:00:00Z'), updatedAt: Date.parse('2026-12-20T12:00:01Z'),
    bytesReceived: 10, totalBytes: 100, eta: Date.parse('2026-12-20T12:01:00Z'),
    paused: false, canResume: false, cancelled: false, exists: true, fileName: 'report.csv'
  })
  assert.deepEqual(f.rows.get(91), { downloadId: 91, id: first.id, seq: 1, startedAt: first.startedAt })
  f.api.downloads.onCreated.emit(f.downloads.get(92))
  await f.change(93, { exists: false })
  assert.equal(f.port.frames.length, 1)
})

test('missing and unsafe names have no URL fallback, later safe names stay out of storage', async () => {
  const bad = [
    undefined, null, 3, '', '/private/', '/private/   ', '.', '/private/..',
    'https://example.test/private', 'file:///tmp/private', 'data:text/plain,password',
    'blob:https://example.test/secret', '//example.test/secret', '  //example.test/secret', '/private/token:abc',
    '/tmp/bad\nname', 'bad\u0000name', 'bad\u2028name', 'doc\u202Eexe.pdf',
    'bad\u2066name', '\uD800', 'a' + '\u0301'.repeat(130) + '.jpg'
  ]
  const f = fixture(bad.map((filename, i) => download(i, { filename })))
  await f.flush()
  assert.equal(f.port.frames.length, bad.length)
  for (const frame of f.port.frames) assert.equal('fileName' in frame, false)
  await f.ack(f.port.frames[0])
  await f.change(0, { filename: 'C:\\Secret\\ report (2).pdf ' })
  assert.equal(f.port.frames.at(-1).fileName, 'report (2).pdf')
  assert.deepEqual(Object.keys(f.rows.get(0)).sort(), ['downloadId', 'id', 'seq', 'startedAt'])
  await f.ack(f.port.frames.at(-1))
  await f.change(0, { filename: '/Users/private/march.pdf', state: 'complete' })
  assert.equal(f.port.frames.at(-1).fileName, 'march.pdf')
  await f.ack(f.port.frames.at(-1))
  assert.ok(!f.rows.has(0))
})

test('long names keep common file extensions and use whole graphemes within the wire limit', async () => {
  const family = '👨‍👩‍👧‍👦'
  const f = fixture([
    download(1, { filename: 'a'.repeat(56) + '.txt' }),
    download(2, { filename: 'b'.repeat(57) + '.txt' }),
    download(3, { filename: family.repeat(30) + '.zip' }),
    download(4, { filename: 'e\u0301'.repeat(70) })
  ])
  await f.flush()
  assert.deepEqual(f.port.frames.map(frame => frame.fileName), [
    'a'.repeat(56) + '.txt', 'b'.repeat(55) + '….txt', family.repeat(17) + '….zip', 'e\u0301'.repeat(59) + '…'
  ])
})

test('only terminal snapshots carry an end time, invalid or missing dates use observation time', async () => {
  const f = fixture([download(1, { endTime: '2026-12-20T12:00:00.500Z' })])
  await f.flush()
  assert.equal('endedAt' in f.port.frames[0], false)
  await f.ack(f.port.frames[0])
  await f.change(1, { state: 'interrupted', canResume: true })
  assert.equal('endedAt' in f.port.frames.at(-1), false)
  await f.ack(f.port.frames.at(-1))
  await f.change(1, { canResume: false })
  assert.equal(f.port.frames.at(-1).endedAt, Date.parse('2026-12-20T12:00:00.500Z'))
  for (const endTime of [undefined, 'invalid', '2026-12-20T11:59:59Z', '2026-12-20T12:01:00Z']) {
    const item = download(2, { state: 'complete', endTime })
    const g = fixture([item])
    g.api.downloads.onCreated.emit(item)
    await g.flush()
    const [frame] = g.port.frames
    assert.equal(frame.endedAt, frame.updatedAt)
  }
})

test('polling uses fresh bytes, preserves unknown totals, suppresses expired ETA and keeps resumable jobs alive', async () => {
  const item = download(4, { totalBytes: 0, estimatedEndTime: '2026-12-20T12:00:00Z' })
  const f = fixture([item])
  await f.flush()
  const [first] = f.port.frames
  assert.equal(first.totalBytes, -1)
  assert.equal(first.eta, null)
  await f.ack(first)
  Object.assign(item, { bytesReceived: 100, totalBytes: 100 })
  await f.tick()
  const next = f.port.frames.at(-1)
  assert.equal(next.bytesReceived, 100)
  assert.equal(next.state, 'in_progress')
  assert.equal(next.seq, first.seq + 1)
  assert.equal(next.updatedAt - first.updatedAt, 2000)
  await f.ack(next)
  for (const values of [
    { paused: true, canResume: true, estimatedEndTime: '2026-12-20T12:01:00Z' },
    { paused: false, state: 'interrupted', canResume: true, error: 'NETWORK_TIMEOUT' }
  ]) {
    await f.change(4, values)
    const frame = f.port.frames.at(-1)
    assert.equal(frame.eta, null)
    await f.ack(frame)
    assert.equal(f.rows.size, 1)
    assert.ok(!f.port.closed)
  }
  await f.change(4, { error: 'USER_CANCELED' })
  const cancelled = f.port.frames.at(-1)
  assert.equal(cancelled.cancelled, true)
  await f.ack(cancelled)
  assert.equal(f.rows.size, 0)
  assert.equal(f.timer, undefined)
  assert.ok(f.port.closed)
})

test('reconnect re-queries an offline completion under its original ID, then retires the acknowledged mapping', async () => {
  const item = download(5)
  const f = fixture([item])
  await f.flush()
  const [first] = f.port.frames
  f.port.onDisconnect.emit()
  item.state = 'complete'
  item.endTime = '2026-12-20T12:00:01.500Z'
  await f.tick()
  assert.equal(f.ports.length, 2)
  const [completion] = f.port.frames
  assert.equal(completion.id, first.id)
  assert.equal(completion.seq, 2)
  assert.equal(completion.startedAt, first.startedAt)
  assert.equal(completion.state, 'complete')
  assert.equal(completion.eta, null)
  assert.deepEqual(f.searches.at(-1), { id: 5 })
  await f.ack(completion)
  assert.equal(f.rows.size, 0)
  assert.equal(completion.endedAt, Date.parse(item.endTime))
  assert.equal(f.timer.ms, 900_000 - 1500)
  assert.ok(!f.port.closed)
  f.port.onDisconnect.emit()
  assert.equal(f.timer, undefined)
  await f.invoke(completion)
  assert.deepEqual(f.shown, [])
  assert.equal(f.ports.length, 2)
})

test('worker restart reads only pending numeric IDs, including an interrupted job, and drops missing rows', async () => {
  const items = [download(7), download(8)]
  const previous = fixture(items)
  await previous.flush()
  const [first] = previous.port.frames
  const f = fixture([download(7, { state: 'interrupted', error: 'SERVER_FAILED' })], [...previous.rows.values()])
  await f.flush()
  assert.equal(f.port.frames.length, 1)
  const [failure] = f.port.frames
  assert.equal(failure.id, first.id)
  assert.equal(failure.seq, 2)
  assert.equal(failure.cancelled, false)
  assert.equal(failure.state, 'interrupted')
  assert.equal(f.rows.has(8), false)
  await f.ack(failure)
  assert.ok(f.port.closed)
  assert.equal(f.timer, undefined)
})

test('only an explicit same-port exact-sequence invocation can reveal a still-existing completed file', async () => {
  const f = fixture()
  await f.flush()
  assert.equal(f.ports.length, 0)
  const item = download(101)
  f.downloads.set(item.id, item)
  f.api.downloads.onCreated.emit(item)
  await f.flush()
  const [first] = f.port.frames
  await f.invoke(first)
  await f.change(101, { state: 'complete' }) // racing with the running ACK
  assert.equal(f.port.frames.length, 1)
  await f.ack(first)
  const final = f.port.frames.at(-1)
  assert.equal(final.state, 'complete')
  await f.ack(final)
  await f.invoke(first)
  await f.invoke(final, { kind: 'focusApp' })
  await f.invoke(final, { id: crypto.randomUUID() })
  await f.invoke(final, { v: 2 })
  assert.deepEqual(f.shown, [])
  await f.invoke(final)
  assert.deepEqual(f.shown, [101])
  item.exists = false
  await f.invoke(final)
  assert.deepEqual(f.shown, [101])
  assert.ok(f.port.closed)
})

test('an erased, stale or unconfirmed item cannot generate completion or a Reveal action', async () => {
  const f = fixture([download(17), download(18)])
  await f.flush()
  const [first, other] = f.port.frames
  f.api.downloads.onErased.emit(17)
  await f.ack(first)
  await f.ack(other)
  f.downloads.get(18).startTime = '2026-12-21T05:02:01Z'
  await f.tick()
  assert.equal(f.rows.size, 0)
  assert.equal(f.port.frames.length, 2)
  assert.equal(f.timer, undefined)
  assert.ok(f.port.closed)
})

test('stalled ACK triggers bounded retries, stale port messages are ignored', async () => {
  const f = fixture([download(27)])
  await f.flush()
  const original = f.port
  const [start] = original.frames
  await f.tick(6100)
  assert.ok(original.closed)
  await f.tick()
  assert.equal(f.ports.length, 2)
  original.onMessage.emit({ v: 1, type: 'ack', id: start.id, seq: start.seq, result: 'applied' })
  await f.flush()
  assert.ok(f.rows.has(27))
  assert.equal(f.port.frames[0].seq, 2)
  await f.ack(f.port.frames[0])
  await f.change(27, { state: 'complete' })
  const final = f.port.frames.at(-1)
  await f.ack(final, 'ignored')
  await f.invoke(final)
  assert.deepEqual(f.shown, [])
  assert.ok(f.port.closed)
})

test('a failing lookup stays silent while the next download gets a fresh heartbeat', async () => {
  const f = fixture([download(41), download(42)])
  await f.flush()
  const [a, b] = f.port.frames
  await f.ack(a)
  await f.ack(b)
  const search = f.api.downloads.search
  f.api.downloads.search = async query => {
    if (query.id === 41) throw new Error('temporarily unavailable')
    return search(query)
  }
  await f.tick()
  assert.equal(f.port.frames.length, 3)
  assert.equal(f.port.frames.at(-1).id, b.id)
  f.api.downloads.search = search
  await f.tick()
  assert.equal(f.port.frames.at(-1).id, a.id)
})

test('disconnect during a Chrome lookup discards stale bytes and reconnects from a new search', async () => {
  const item = download(58)
  const f = fixture([item])
  await f.flush()
  const port = f.port
  await f.ack(port.frames[0])
  const search = f.api.downloads.search
  f.api.downloads.search = async () => {
    port.onDisconnect.emit()
    return [{ ...item, bytesReceived: 90 }]
  }
  await f.tick()
  assert.equal(f.ports.length, 1)
  item.bytesReceived = 95
  f.api.downloads.search = search
  await f.tick()
  assert.equal(f.ports.length, 2)
  assert.equal(f.port.frames[0].bytesReceived, 95)
})

test('closed port cannot fulfill an in-flight Finder request after a disconnect', async () => {
  const item = download(51)
  const f = fixture([item])
  await f.flush()
  await f.ack(f.port.frames[0])
  await f.change(51, { state: 'complete' })
  const frame = f.port.frames.at(-1)
  await f.ack(frame)
  f.api.downloads.search = async () => {
    f.port.onDisconnect.emit()
    return [item]
  }
  await f.invoke(frame)
  assert.deepEqual(f.shown, [])
})

test('Reveal expires per download from completion, with no polling before idle disconnect', async () => {
  const f = fixture([download(1), download(2)])
  await f.flush()
  for (const frame of [...f.port.frames]) await f.ack(frame)
  await f.change(1, { state: 'complete', endTime: '2026-12-20T12:00:00.250Z' })
  const first = f.port.frames.at(-1)
  await f.ack(first)
  await f.change(2, { state: 'complete' })
  const second = f.port.frames.at(-1)
  f.elapse(500) // ACK latency doesn't extend either deadline.
  await f.ack(second)
  assert.equal(f.timer.ms, 900_000 - 750 - 500)
  const count = f.searches.length
  await f.tick()
  assert.ok(!f.port.closed)
  assert.equal(f.timer.ms, 750)
  await f.invoke(first)
  assert.equal(f.searches.length, count)
  await f.invoke(second)
  assert.deepEqual(f.shown, [2])
  await f.tick()
  assert.equal(f.searches.length, count + 1)
  assert.ok(f.port.closed)
  assert.equal(f.timer, undefined)
  assert.equal(f.rows.size, 0)
})

test('a new download interrupts an idle Reveal timer and restores the original deadline on erasure', async () => {
  const f = fixture([download(1)])
  await f.flush()
  await f.ack(f.port.frames[0])
  await f.change(1, { state: 'complete' })
  const final = f.port.frames.at(-1)
  await f.ack(final)
  assert.equal(f.timer.ms, 900_000)
  f.elapse(10_000)
  const item = download(2)
  f.downloads.set(2, item)
  f.api.downloads.onCreated.emit(item)
  await f.flush()
  assert.equal(f.ports.length, 1)
  assert.equal(f.timer.ms, 2000)
  await f.ack(f.port.frames.at(-1))
  await f.tick()
  f.api.downloads.onErased.emit(2)
  await f.flush()
  assert.equal(f.timer.ms, 888_000)
  await f.invoke(final)
  assert.deepEqual(f.shown, [1])
  await f.tick()
  assert.ok(f.port.closed)
  assert.equal(f.timer, undefined)
})

test('near-expired offline completion does not disturb a concurrent heartbeat', async () => {
  const startTime = '2026-12-20T11:30:00Z'
  const old = download(1, { state: 'complete', startTime, endTime: '2026-12-20T11:45:02Z' })
  const row = { id: crypto.randomUUID(), downloadId: 1, startedAt: Date.parse(startTime), seq: 2 }
  const f = fixture([old, download(2)], [row])
  await f.flush()
  const [final, active] = f.port.frames
  await f.ack(final)
  await f.ack(active)
  assert.equal(f.timer.ms, 1000)
  await f.tick()
  await f.invoke(final)
  assert.deepEqual(f.shown, [])
  assert.ok(!f.port.closed)
  assert.equal(f.port.frames.length, 2)
  assert.equal(f.timer.ms, 1000)
  await f.tick()
  assert.equal(f.port.frames.at(-1).id, active.id)
  assert.equal(f.port.frames.at(-1).updatedAt - active.updatedAt, 2000)
})

test('a stale offline completion cannot re-open a Reveal window on acknowledgement', async () => {
  const item = download(1, { state: 'complete', startTime: '2026-12-20T11:00:00Z', endTime: '2026-12-20T11:45:01Z' })
  const row = { id: crypto.randomUUID(), downloadId: 1, startedAt: Date.parse(item.startTime), seq: 1 }
  const f = fixture([item], [row])
  await f.flush()
  const [frame] = f.port.frames
  assert.equal(frame.endedAt, Date.parse(item.endTime))
  await f.ack(frame)
  await f.invoke(frame)
  assert.deepEqual(f.shown, [])
  assert.ok(f.port.closed)
  assert.equal(f.timer, undefined)
})

test('expiry rejects both stale clicks and clicks awaiting Chrome when the timer is delayed', async () => {
  const f = fixture([download(1)])
  await f.flush()
  await f.ack(f.port.frames[0])
  await f.change(1, { state: 'complete' })
  const final = f.port.frames.at(-1)
  await f.ack(final)
  f.elapse(899_999)
  const search = f.api.downloads.search
  f.api.downloads.search = async query => {
    f.elapse(1)
    return search(query)
  }
  const count = f.searches.length
  await f.invoke(final)
  await f.invoke(final)
  assert.equal(f.searches.length, count + 1)
  assert.deepEqual(f.shown, [])
  await f.tick(0)
  assert.ok(f.port.closed)
})

test('a burst retains only 128 live Reveal mappings and releases the channel on erasure', async () => {
  const f = fixture()
  await f.flush()
  for (let id = 1; id <= 129; id++) {
    const item = download(id, { state: 'complete' })
    f.downloads.set(id, item)
    f.api.downloads.onCreated.emit(item)
  }
  await f.flush()
  const frames = f.port.frames
  assert.equal(frames.length, 129)
  for (const frame of frames) await f.ack(frame)
  await f.invoke(frames[0])
  await f.invoke(frames[1])
  await f.invoke(frames.at(-1))
  assert.deepEqual(f.shown, [2, 129])
  f.api.downloads.onErased.emit(2)
  await f.flush()
  assert.ok(f.port.closed)
  assert.equal(f.timer, undefined)
  assert.equal(f.rows.size, 0)
})
