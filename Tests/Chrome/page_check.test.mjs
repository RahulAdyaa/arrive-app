import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import { runInNewContext } from 'node:vm'

const script = readFileSync(new URL('./page_check.js', import.meta.url), 'utf8')

async function probe(hostname, { status = 200, player = true, failPause, changeSong } = {}) {
  const reports = []
  const metadata = { title: 'Paper Lantern', artist: 'Example' }
  let pauseTime
  const video = {
    currentTime: 0, readyState: 4, volume: 1, paused: false,
    pause() {
      pauseTime = this.currentTime
      this.paused = !failPause
      if (changeSong) metadata.title = 'Another song'
    },
    async play() { this.paused = false }
  }
  const selector = hostname === 'music.youtube.com' ? 'ytmusic-player' : '#movie_player'
  await runInNewContext(script, {
    document: {
      readyState: 'complete', contentType: 'text/html',
      querySelector(q) {
        return player && (q === 'video' || q === selector + ' video.html5-main-video') ? video : null
      }
    },
    location: { hostname, pathname: '/watch' },
    performance: { getEntriesByType: () => [{ responseStatus: status }] },
    navigator: { mediaSession: { metadata } },
    chrome: { runtime: { sendMessage: msg => reports.push(msg) } },
    setTimeout(fn, ms) {
      if (!video.paused) video.currentTime += ms / 1000
      fn()
    }
  })
  for (const msg of reports) {
    assert.deepEqual(Object.keys(msg).sort(), ['artist', 'state', 'title'])
    assert.equal(typeof msg.artist, 'boolean')
    assert.equal(typeof msg.title, 'boolean')
  }
  return { pauseTime, states: reports.map(msg => msg.state) }
}

for (const host of ['www.youtube.com', 'music.youtube.com']) {
  test(host + ' must advance for a second before the pause and resume check', async () => {
    const { pauseTime, states } = await probe(host)
    assert.ok(pauseTime >= 1)
    assert.deepEqual(states.slice(-3), ['playing', 'paused', 'pass'])
  })

  test(host + ' rejects a track switch and a failed pause', async () => {
    assert.equal((await probe(host, { changeSong: true })).states.at(-1), 'track-changed')
    assert.equal((await probe(host, { failPause: true })).states.at(-1), 'pause-failed')
  })
}

test('an empty watch page is distinct from HTTP failures', async () => {
  for (const [status, expected] of [[200, 'no-player'], [401, 'login-required'],
    [403, 'access-denied'], [429, 'rate-limited'], [503, 'http-error']]) {
    const { states } = await probe('music.youtube.com', { status, player: false })
    assert.equal(states.at(-1), expected)
  }
})
