// Isolated world only. The worker drives every read, even in hidden tabs.
// There is no page timer, page message bridge or automatic playback.
(() => {
  if (window !== window.top || globalThis.arriveMediaReader) return
  const port = chrome.runtime.connect({name: 'arrive-media-v1'})
  const events = new AbortController()
  const signal = events.signal
  const primary = site => document.querySelector(site === 'youtubeMusic'
    ? 'ytmusic-player video.html5-main-video' : '#movie_player video.html5-main-video')
  const ad = () => document.querySelector('#movie_player.ad-showing, #movie_player.ad-interrupting, ytmusic-player[ad-playing]')
  // YouTube can replace history state while the same video is paused.
  // Keep the watch ID local to distinguish this from a change of video.
  function watchID() {
    if (location.pathname !== '/watch') return
    const value = new URLSearchParams(location.search).get('v')
    if (value && /^[A-Za-z0-9_-]{11}$/.test(value)) return value
  }
  let current
  let queued = false
  const changed = () => {
    if (queued || signal.aborted) return
    queued = true
    queueMicrotask(() => {
      queued = false
      if (!signal.aborted) port.postMessage({type: 'changed'})
    })
  }
  let showingAd = false
  const attributes = new MutationObserver(() => {
    const next = !!ad()
    if (next !== showingAd) {
      showingAd = next
      changed()
    }
  })
  let watched
  function read(site) {
    const element = primary(site)
    const parent = element?.closest('#movie_player, ytmusic-player')
    if (watched !== parent) {
      attributes.disconnect()
      watched = parent
      if (parent) {
        const config = {attributes: true, attributeFilter: ['class', 'ad-playing']}
        if (site === 'youtubeMusic') {
          const outer = element.closest('ytmusic-player')
          if (outer && outer !== parent) attributes.observe(outer, config)
        }
        attributes.observe(parent, config)
      }
    }
    showingAd = !!ad()
    if (document.prerendering || (site === 'youtube' && location.pathname !== '/watch') ||
        !element || showingAd || element.error ||
        element.muted || !(element.volume > 0) || !(element.playbackRate > 0) ||
        !Number.isFinite(element.currentTime)) {
      current = undefined
      return {state: 'none'}
    }
    // Keep the element identity through a seek. Only the worker knows
    // whether this document already owns a card and when the hold ends.
    if (element.ended || element.seeking || element.readyState < 2) return {state: 'busy'}
    const metadata = navigator.mediaSession?.metadata
    const title = arriveMusicText(metadata?.title)
    const artist = arriveMusicText(metadata?.artist)
    // These comparisons are local. Never put the page or media URL in a message.
    const source = element.currentSrc
    const navigationKey = window.navigation?.currentEntry?.key
    const video = watchID()
    if (!current || element !== current.element || current.source !== source || current.video !== video ||
        current.navigationKey !== navigationKey || title !== current.title || artist !== current.artist) {
      current = {element, source, video, navigationKey, title, artist, generation: crypto.randomUUID()}
    }
    const result = {state: element.paused ? 'paused' : 'playing', generation: current.generation,
                    position: element.currentTime}
    if (title) result.title = title
    if (artist) result.artist = artist
    return result
  }
  function receive(message, sender, respond) {
    if (signal.aborted || sender.id !== chrome.runtime.id || sender.tab ||
        !['youtube', 'youtubeMusic'].includes(message?.site)) return
    if (message.type === 'read') {
      respond(read(message.site))
      return
    }
    if (message.type !== 'control') return
    const sample = read(message.site)
    const wall = Date.now()
    if (!sample.generation || sample.generation !== message.generation ||
        !Number.isFinite(message.expires) || wall >= message.expires || message.expires - wall > 2000 ||
        !Number.isFinite(message.expiresMono) || performance.timeOrigin + performance.now() >= message.expiresMono) {
      respond('stale')
      return
    }
    if (message.action === 'pause' && sample.state === 'playing') {
      current.element.pause()
      respond('ok')
    } else if (message.action === 'play' && sample.state === 'paused') {
      current.element.play().then(() => respond('ok'), () => respond('failed'))
      return true
    } else {
      respond('stale')
    }
  }
  function dispose() {
    events.abort()
    attributes.disconnect()
    chrome.runtime.onMessage.removeListener(receive)
    current = watched = undefined
    delete globalThis.arriveMediaReader
  }
  globalThis.arriveMediaReader = true
  chrome.runtime.onMessage.addListener(receive)
  port.onDisconnect.addListener(dispose)
  for (const event of ['play', 'playing', 'pause', 'ended', 'volumechange', 'seeking', 'seeked',
                        'emptied', 'loadstart', 'error', 'ratechange']) {
    document.addEventListener(event, e => {
      if (e.target !== current?.element && !e.target?.matches?.('video.html5-main-video')) return
      if (['emptied', 'loadstart', 'ended'].includes(event)) current = undefined
      changed()
    }, {capture: true, signal})
  }
  window.navigation?.addEventListener('currententrychange', () => {
    if (!current?.navigationKey || !current.video || current.video !== watchID() ||
        current.navigationKey !== window.navigation.currentEntry?.key) current = undefined
    changed()
  }, {signal})
  window.addEventListener('pagehide', () => { dispose(); port.disconnect() }, {signal})
})()
