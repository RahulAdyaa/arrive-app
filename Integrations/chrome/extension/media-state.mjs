import './media-text.js'

export const busyLimit = 3000
export const maxCounter = 2_147_483_647
const counter = x => Number.isInteger(x) && x > 0 && x <= maxCounter
export const record = v => v !== null && typeof v === 'object' && !Array.isArray(v)
const exact = (v, keys) => record(v) && Object.keys(v).length === keys.length &&
                           keys.every(k => Object.hasOwn(v, k))

export function command(v) {
  return exact(v, ['v', 'source', 'type', 'id', 'seq', 'request', 'action']) &&
    v.v === 1 && v.source === 'chrome.media' && v.type === 'command' &&
    typeof v.id === 'string' && /^[a-f0-9]{32}$/.test(v.id) && counter(v.seq) && counter(v.request) &&
    ['play', 'pause'].includes(v.action)
}

export function sample(v) {
  if (exact(v, ['state']) && v.state === 'none') return null
  if (exact(v, ['state']) && v.state === 'busy') return {state: 'busy'}
  if (!record(v) || !['playing', 'paused'].includes(v.state) ||
      !Number.isFinite(v.position) || v.position < 0 ||
      typeof v.generation !== 'string' ||
      !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(v.generation) ||
      Object.keys(v).some(k => !['position', 'generation', 'state', 'title', 'artist'].includes(k))) {
    throw new Error('Invalid observation')
  }
  const observed = {state: v.state, position: v.position, generation: v.generation}
  for (const key of ['title', 'artist']) {
    if (Object.hasOwn(v, key) && typeof v[key] !== 'string') throw new Error('Invalid field')
    const text = arriveMusicText(v[key])
    if (text) observed[key] = text
  }
  return observed
}

// Keep the order of starts separate from route identity. An uninterrupted
// track change rotates the route but cannot make an old tab jump the queue.
export function transition(previous, next, now) {
  if (!next) return
  const last = previous && now - previous.at < 2400 &&
    (previous.busySince === undefined || now - previous.busySince < busyLimit) ? previous : undefined
  // A replacement track can be loaded but still paused just before autoplay.
  // Preserve only an existing eligible card. No title or action comes from a busy read.
  if (next.state === 'busy' || (next.state === 'paused' && last?.state === 'playing' &&
      last.generation !== next.generation && last.busySince !== undefined)) {
    if (!last?.eligible || (last.state === 'paused' && now - last.since >= 300_000)) return
    return {...last, at: now, busySince: last.busySince ?? now}
  }
  if (next.state === 'paused') {
    if (!last || last.generation !== next.generation || (!last.eligible && last.pauseSince === undefined)) return
    const since = last.state === 'paused' ? last.since : last.pauseSince ?? now
    if (now - since >= 300_000) return
    return {...next, at: now, since, eligible: true}
  }
  const live = last?.state === 'playing'
  // A seek, a loop, or the first reading of the next track may move
  // backwards. Only previously qualified playback gets this continuity.
  const progressed = live && (next.position > last.position || (last.eligible &&
    (last.busySince !== undefined || next.position < last.position || next.generation !== last.generation)))
  const continuous = live && (progressed || next.generation !== last.generation ||
    (next.position === last.position && now - last.progressAt < 1000))
  const since = continuous ? last.since : now
  const progressAt = continuous && !progressed ? last.progressAt : now
  const eligible = continuous && now - since >= 1000 && (progressed || (last.eligible && now - progressAt < 1000))
  // Preserve only the previous pause deadline while this same player
  // requalifies. No heartbeat can be emitted for an unqualified resume.
  const pauseSince = !eligible && last?.generation === next.generation
    ? last.state === 'paused' ? last.since : continuous ? last.pauseSince : undefined
    : undefined
  return {...next, at: now, since, progressAt, eligible, pauseSince}
}

export function winner(slots, incumbent, now) {
  let best
  for (const slot of slots) {
    const s = slot.current
    if (!s?.eligible || now - s.at >= 2400 || (s.state === 'paused' && now - s.since >= 300_000)) continue
    if (s.busySince !== undefined && (slot !== incumbent || now - s.busySince >= busyLimit)) continue
    const prev = best?.current
    if (!prev || (s.state !== prev.state ? s.state === 'playing' :
        s.since === prev.since ? slot === incumbent : s.since > prev.since)) best = slot
  }
  return best
}

// No buffering across reconnects, stalls or permission changes.
export class Budget {
  constructor(now) { this.at = now; this.tokens = 10 }
  take(now) {
    this.tokens = Math.min(10, this.tokens + (now - this.at) / 100)
    this.at = now
    if (this.tokens < 1) return false
    this.tokens -= 1
    return true
  }
}
