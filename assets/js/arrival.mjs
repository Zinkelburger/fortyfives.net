// How the visitor reached the page they are on, for the site analytics
// (Website45sV3Web.SiteTracking): a link or typed address ("navigate"),
// a reload, or the browser's Back or Forward. Sent with every LiveView
// join; the server tells a tapped live link and a reconnect apart itself.
//
// Back and Forward arrive three ways, and each needs its own reading:
//   - a page loaded again from the server: the browser's navigation entry
//     says "back_forward";
//   - a page restored from the back/forward cache: LiveView reloads it at
//     once, so the load reads "reload". The restore is noted in
//     sessionStorage for the load that follows;
//   - a move between two live pages: LiveView's "phx:navigate" with `pop`.
//
// Where the browser has the Navigation API the direction is known too
// ("back" or "forward"); elsewhere a page load says "back_forward".
//
// With them go two timings: on a page load, how long after the navigation
// started the page was ready to join (`_ms`); on a join after the connection
// dropped, how long it was down (`_gap`) and whether the page was in the
// background for any of that (`_hid`). See `watch`.
const RESTORED_KEY = 'ff_restored'
const DIRECTIONS = ['back', 'forward', 'back_forward']
const WOKE_MS = 5000

export function createArrival(win = window) {
  const loaded = loadKind(win, takeRestored(win))
  const redirects = navigationEntry(win)?.redirectCount || 0
  let popped = null
  let closedAt = null
  let hiddenWhileClosed = false
  let shownAt = null
  const hidden = () => win.document?.visibilityState === 'hidden'

  win.addEventListener('pageshow', event => {
    if (event.persisted) store(win, direction(win))
  }, true)

  // A Back or Forward between live pages announces itself before the new
  // page joins; a tapped link only after. So the link's start clears it.
  win.addEventListener('phx:navigate', event => {
    if (event.detail?.pop) popped = event.detail.direction === 'backward' ? 'back' : 'forward'
  })
  win.addEventListener('phx:page-loading-start', event => {
    if (event.detail?.kind === 'redirect') popped = null
  })

  win.document?.addEventListener('visibilitychange', () => {
    if (!hidden()) shownAt = Date.now()
    else if (closedAt !== null) hiddenWhileClosed = true
  })

  return {
    // `socket`: the Phoenix socket under LiveView. It closes again on every
    // failed attempt to reconnect; the first close is when it went down.
    // A sleeping phone runs no script: its socket is only found closed as
    // the page wakes, so a close just after the page is shown again counts
    // as one in the background, and `_gap` is then shorter than the sleep.
    watch(socket) {
      socket.onClose(() => {
        if (closedAt !== null) return
        closedAt = Date.now()
        hiddenWhileClosed = hidden() || (shownAt !== null && closedAt - shownAt < WOKE_MS)
      })
      // The page has joined again: the outage is told. Not sooner, since the
      // params are read for every attempt to connect as well as for the join.
      win.addEventListener('phx:page-loading-stop', () => {
        if (!socket.isConnected()) return
        closedAt = null
        hiddenWhileClosed = false
      })
    },

    // Read as the socket connects and again as a page joins.
    params() {
      const params = popped ? {_nav: popped} : {_nav: loaded, _redir: redirects}
      const ms = sinceNavigation(win)
      if (!popped && ms !== null) params._ms = ms
      if (closedAt !== null) {
        params._gap = Date.now() - closedAt
        if (hiddenWhileClosed) params._hid = 1
      }
      return params
    },
  }
}

function sinceNavigation(win) {
  try {
    return Math.round(win.performance.now())
  } catch (_error) {
    return null
  }
}

function loadKind(win, restored) {
  const type = navigationEntry(win)?.type || null
  if (restored && type === 'reload') return restored
  return type === 'back_forward' ? direction(win) : type
}

function navigationEntry(win) {
  try {
    return win.performance.getEntriesByType('navigation')[0]
  } catch (_error) {
    return undefined
  }
}

// Which way a Back/Forward went: the entry left behind sits after this one
// in the tab's history for Back, before it for Forward.
function direction(win) {
  const activation = win.navigation?.activation
  const from = activation?.from
  const here = win.navigation?.currentEntry
  if (activation?.navigationType !== 'traverse' || !from || !here) return 'back_forward'
  if (!(from.index >= 0) || !(here.index >= 0) || from.index === here.index) return 'back_forward'
  return here.index < from.index ? 'back' : 'forward'
}

function store(win, kind) {
  try {
    win.sessionStorage.setItem(RESTORED_KEY, kind)
  } catch (_error) {}
}

function takeRestored(win) {
  try {
    const kind = win.sessionStorage.getItem(RESTORED_KEY)
    win.sessionStorage.removeItem(RESTORED_KEY)
    return DIRECTIONS.includes(kind) ? kind : null
  } catch (_error) {
    return null
  }
}
