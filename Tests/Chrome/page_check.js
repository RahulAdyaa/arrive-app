(async () => {
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
  const music = location.hostname === 'music.youtube.com'
  const player = () => document.querySelector(music ? 'ytmusic-player video.html5-main-video' :
                                                     '#movie_player video.html5-main-video')
  const labels = () => {
    const m = navigator.mediaSession?.metadata
    return {title: !!m?.title?.trim(), artist: !!m?.artist?.trim()}
  }
  const ad = () => !!document.querySelector('#movie_player.ad-showing, #movie_player.ad-interrupting, ytmusic-player[ad-playing]')
  const report = state => chrome.runtime.sendMessage({state, ...labels()})
  report("loaded")
  let tried
  const checks = new Set()
  const mark = label => {
    if (!checks.has(label)) {
      checks.add(label)
      report("check-" + label)
    }
  }
  for (let i=0; i<240; ++i) {
    if (document.readyState === "complete" && !checks.has("complete")) {
      mark("complete")
      // Keep diagnostics categorical. Never report addresses or page text.
      const status = performance.getEntriesByType("navigation")[0]?.responseStatus
      if (status === 401) return report("login-required")
      if (status === 403) return report("access-denied")
      if (status === 429) return report("rate-limited")
      if (status >= 400) return report("http-error")
      if (status >= 200 && status < 300) mark("http-ok")
      mark(location.pathname === "/watch" ? "watch-page" : "off-watch-page")
      if (document.contentType !== "text/html") mark("non-html")
    }
    if (document.querySelector("ytmusic-app")) mark("music-app")
    if (document.querySelector("ytmusic-player-bar")) mark("player-bar")
    if (document.querySelector("ytmusic-player")) mark("music-player")
    if (document.querySelector("ytmusic-player-error-message-renderer, .ytp-error")) mark("player-error")
    if (document.querySelector("video")) mark("video")
    if (document.querySelector("audio")) mark("audio")
    const el = player()
    const stage = !el ? (document.querySelector("video, audio") ? "other" : "loading") :
      ad() ? "advert" : el.error ? "unavailable" : el.readyState < 2 ? "buffering" :
      el.muted ? "inaudible" : el.paused ? "idle" : "active"
    mark(stage)
    if (!el || ad()) { await wait(500); continue }
    if (el.paused && el.readyState >= 1 && el !== tried) {
      tried = el
      void el.play().catch(() => {})
    }
    const previous = el.currentTime
    await wait(500)
    if (el !== player() || ad() || el.paused || el.ended ||
        el.muted || !el.volume || el.currentTime <= previous) continue
    if (!labels().title || !labels().artist) {
      if (i >= 215) return report("missing-labels")
      continue
    }
    // Do not race the site's own startup play request. Require a full
    // second of advancing playback before the single pause attempt.
    if (stage !== "active" || document.readyState !== "complete" || el.seeking) continue
    const {title, artist} = navigator.mediaSession.metadata
    const sameTrack = () => el === player() && !ad() && !el.ended && !el.seeking &&
      navigator.mediaSession.metadata?.title === title && navigator.mediaSession.metadata?.artist === artist
    const middle = el.currentTime
    await wait(550)
    if (!sameTrack() || el.paused || el.muted || !el.volume || el.currentTime <= middle) continue
    report("playing")
    el.pause()
    const stopped = el.currentTime
    await wait(350)
    if (!sameTrack()) return report("track-changed")
    if (!el.paused || Math.abs(el.currentTime - stopped) > 0.15) return report("pause-failed")
    report("paused")
    try { await el.play() } catch { return report("play-failed") }
    await wait(800)
    if (!sameTrack()) return report("track-changed")
    if (el.paused || el.muted || !el.volume || el.currentTime <= stopped) return report("resume-failed")
    return report("pass")
  }
  const el = player()
  report(ad() ? "ad" : !el ? (document.querySelector('video, audio') ? "wrong-player" : "no-player") :
         el.paused ? "still-paused" : el.muted ? "muted" : "no-progress")
})().catch(() => chrome.runtime.sendMessage({state:"script-error",title:false,artist:false}))
