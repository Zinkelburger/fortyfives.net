// What the browser knows about a page and the server cannot see, for the
// site analytics (the server's Website45sV3Web.PageSignals):
//
//   - "page_hidden" / "page_shown": the lobby or the table went to the
//     background (another tab or app, a locked phone) and came back, with
//     how long it was away;
//   - "tap": every tap in the lobby, and whether it landed on a control;
//   - "page_exit": as a page unloads, how it was left: Back, Forward, a
//     reload, a link, or closed;
//   - "no_connect": the page ran but had no live connection after
//     NO_CONNECT_MS.
//
// The first three go over the page's live connection, through the hook in
// the app layout. The last two cannot: one is sent as the connection goes
// and the other because there is none. They are sent as beacons.
import {describeClick} from "./click_label.mjs"

export const BEACON_PATH = '/site/signal'
export const NO_CONNECT_MS = 10000
// A navigation the browser announced this long before the page went is
// what took it away; an older one was stopped, and something else did.
const LEAVING_MS = 30000
const MAX_TAPS = 60
const WATCHED = /^\/(play|game)(\/|$)/
const LOBBY = /^\/play(\/|$)/
// The table's list also counts `[phx-hook]`; in the lobby a hook can wrap
// plain text, and a tap on that does nothing.
const LOBBY_CONTROLS = 'button, a, input, select, textarea, label, summary, [phx-click], [role=button]'

export function createPageSignals(win = window) {
  const doc = win.document
  const path = () => win.location.pathname
  const hidden = () => doc.visibilityState === 'hidden'

  let hook = null // the connected page's hook: the way to the server
  let live = false
  let everLive = false
  let hiddenAt = hidden() ? Date.now() : null
  let shown = null // a "page_shown" the connection was not there to take
  let leaving = null // the last navigation away the browser announced
  let gone = false
  let taps = 0

  // The callback form: a push that fails is dropped, without a rejected
  // promise for the error tracking to report.
  function push(name, data = {}) {
    if (!hook || !live) return false
    try {
      hook.pushEvent('page_signal', {name, data}, () => {})
      return true
    } catch (_error) {
      return false
    }
  }

  function beacon(name, data) {
    if (typeof win.navigator?.sendBeacon !== 'function') return
    const body = new URLSearchParams({name, path: path()})
    // A beacon cannot set headers, so the CSRF token goes in the body.
    const token = doc.querySelector("meta[name='csrf-token']")?.getAttribute('content')
    if (token) body.set('_csrf_token', token)
    const all = {...data, vw: win.innerWidth, vh: win.innerHeight, ref: doc.referrer}
    for (const [key, value] of Object.entries(all)) {
      if (value !== undefined && value !== null && value !== '' && value !== false) body.set(key, String(value))
    }
    try {
      win.navigator.sendBeacon(BEACON_PATH, body)
    } catch (_error) {}
  }

  // A page that was hidden while its connection was down says so when the
  // connection is back, if it is still the same page.
  function flush() {
    if (shown && shown.path === path()) push('page_shown', {hidden_ms: shown.hidden_ms})
    shown = null
  }

  doc.addEventListener('visibilitychange', () => {
    // A page being unloaded turns hidden on its way out; "page_exit" says that.
    if (gone) return
    if (hidden()) {
      hiddenAt = Date.now()
      shown = null
      if (WATCHED.test(path())) push('page_hidden')
    } else if (hiddenAt !== null) {
      const hidden_ms = Date.now() - hiddenAt
      hiddenAt = null
      if (WATCHED.test(path()) && !push('page_shown', {hidden_ms})) shown = {hidden_ms, path: path()}
    }
  })

  doc.addEventListener('click', event => {
    const target = event.target
    if (!LOBBY.test(path()) || taps >= MAX_TAPS || typeof target?.closest !== 'function') return
    const {interactive, el, phx, text} = describeClick(target, LOBBY_CONTROLS)
    if (push('tap', {el, phx, text, dead: !interactive})) taps++
  }, true)

  // Chrome and Edge announce a navigation before it happens, the browser's
  // Back included. A closed tab or a typed address is not announced.
  win.navigation?.addEventListener('navigate', event => {
    const to = event.destination
    if (!to || to.sameDocument || event.hashChange || event.downloadRequest != null) return
    leaving = {at: Date.now(), type: event.navigationType, url: to.url, index: to.index,
      user: event.userInitiated === true}
  })

  win.addEventListener('pagehide', event => {
    // In the background for a while already, not just on its way out.
    const background = hiddenAt !== null && Date.now() - hiddenAt >= 1000
    gone = true
    beacon('page_exit', {...exit(win, leaving), cached: event.persisted && 1, hidden: background && 1})
  })
  win.addEventListener('pageshow', event => {
    if (event.persisted) gone = false
  })

  win.setTimeout(() => {
    if (everLive || gone || !doc.querySelector('[data-phx-main]')) return
    beacon('no_connect', {waited_ms: NO_CONNECT_MS, offline: win.navigator?.onLine === false && 1,
      hidden: hidden() && 1})
  }, NO_CONNECT_MS)

  return {
    hook: {
      mounted() {
        hook = this
        live = true
        everLive = true
        flush()
      },
      disconnected() {
        if (hook === this) live = false
      },
      reconnected() {
        hook = this
        live = true
        flush()
      },
      // On a live navigation the next page's hook can mount first.
      destroyed() {
        if (hook !== this) return
        hook = null
        live = false
      },
    },
  }
}

// How the page is being left, from the navigation the browser announced:
// `how`, where to (`to`: a path on this site, `to_host`: another site), and
// `by_site` when a script started it rather than the visitor (the lobby
// sending its players to their table, LiveView reloading a page).
function exit(win, leaving) {
  if (!leaving || Date.now() - leaving.at > LEAVING_MS) return {how: win.navigation ? 'closed' : 'unknown'}

  const out = {how: leaving.type === 'reload' ? 'reload' : 'link', by_site: !leaving.user && 1}
  if (leaving.type === 'traverse') {
    const here = win.navigation.currentEntry?.index
    const known = leaving.index >= 0 && here >= 0 && leaving.index !== here
    out.how = known ? (leaving.index < here ? 'back' : 'forward') : 'back_forward'
  }
  try {
    const url = new URL(leaving.url, win.location.href)
    if (url.origin === win.location.origin) out.to = url.pathname
    else out.to_host = url.hostname
  } catch (_error) {}
  return out
}
