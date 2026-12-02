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
const RESTORED_KEY = 'ff_restored'
const DIRECTIONS = ['back', 'forward', 'back_forward']

export function createArrival(win = window) {
  const loaded = loadKind(win, takeRestored(win))
  const redirects = navigationEntry(win)?.redirectCount || 0
  let popped = null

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

  return {
    params() {
      return popped ? {_nav: popped} : {_nav: loaded, _redir: redirects}
    },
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
