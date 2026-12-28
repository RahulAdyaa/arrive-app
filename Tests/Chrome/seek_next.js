// Loaded only in the disposable foreground profile. Exercise the site's own
// controls independently of the extension. Report milestones, never page data.
async function seekAndNext(video) {
  const mark = state => chrome.runtime.sendMessage(state)
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms))
  const ad = () => document.querySelector('#movie_player.ad-showing, #movie_player.ad-interrupting, ytmusic-player[ad-playing]')
  const watch = () => new URLSearchParams(location.search).get('v')
  const title = () => navigator.mediaSession?.metadata?.title
  const music = location.hostname === 'music.youtube.com'
  const first = watch()
  // Allow the Mac to see the first track and qualify playback before seeking.
  await wait(3500)
  const before = title()
  if (!first || watch() !== first || !before || video.paused || ad()) return mark('unstable-start')
  const target = video.currentTime + 60
  let settled = false
  video.addEventListener('seeked', () => { settled = true }, {once: true})
  mark('seek-start')
  video.currentTime = target
  for (let i = 0; i < 80; i++) {
    if (ad()) return mark('ad-between')
    if (settled && !video.seeking && !video.paused && video.currentTime > target + 0.25) break
    await wait(100)
  }
  if (!settled || video.currentTime <= target + 0.25 || watch() !== first) return mark('seek-failed')
  mark('seeked')
  // Require another heartbeat on the first track before switching songs.
  await wait(3500)
  if (ad()) return mark('ad-between')
  const next = document.querySelector(music ? 'ytmusic-player-bar .next-button' : '#movie_player .ytp-next-button')
  if (!next || next.disabled || next.getAttribute('aria-disabled') === 'true') return mark('no-next')
  mark('next-start')
  next.click()
  for (let i = 0; i < 150; i++) {
    await wait(100)
    if (ad()) return mark('ad-between')
    const current = document.querySelector(music ? 'ytmusic-player video.html5-main-video' : '#movie_player video.html5-main-video')
    if (!current || current.paused || current.seeking || current.readyState < 2) continue
    if (watch() && watch() !== first && title() && title() !== before &&
        current.currentTime > 2 && current.currentTime < target) return mark('next-playing')
  }
  mark('next-failed')
}
