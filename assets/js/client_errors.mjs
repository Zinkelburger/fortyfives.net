// Script errors on the page, for the site analytics (the server's
// ClientEvents records them as "client_error"): the first few a page load
// throws from the site's own scripts. A browser extension's errors and
// other sites' scripts are left out: they name another origin or none.
//
// Errors are kept until a page's hook can send them, so one thrown while
// the page is still joining is not lost.
const MAX_PER_LOAD = 3
const ASSET_DIGEST = /-[0-9a-f]{32}(?=\.)/

// "app.js" for this site's "/assets/app-<digest>.js"; null for anything
// that is not this site's.
export function ownSource(filename, origin) {
  if (!filename) return null
  try {
    const url = new URL(filename)
    if (url.origin !== origin) return null
    return url.pathname.split('/').pop().replace(ASSET_DIGEST, '') || null
  } catch (_error) {
    return null
  }
}

export function createClientErrors(win = window) {
  const waiting = []
  const seen = new Set()
  let send = null

  const report = entry => {
    if (seen.size >= MAX_PER_LOAD || seen.has(entry.message)) return
    seen.add(entry.message)
    if (send) send(entry)
    else waiting.push(entry)
  }

  win.addEventListener('error', event => {
    const source = ownSource(event.filename, win.location.origin)
    if (!source) return
    report({
      kind: 'error', message: String(event.message || ''), source,
      line: event.lineno || 0, col: event.colno || 0,
    })
  })

  // A rejected promise names no file; its stack does.
  win.addEventListener('unhandledrejection', event => {
    const reason = event.reason
    const stack = String(reason?.stack || '')
    if (!stack.includes(`${win.location.origin}/assets/`)) return
    report({kind: 'rejection', message: String(reason?.message || reason), source: 'promise'})
  })

  return {
    hook: {
      mounted() {
        this.sendError = entry => {
          try { this.pushEvent('site_track', {name: 'client_error', data: entry}) } catch (_error) {}
        }
        send = this.sendError
        waiting.splice(0).forEach(send)
      },
      // A live navigation mounts the next page's hook around when this one
      // goes: only a hook that is still the sender steps down.
      destroyed() { if (send === this.sendError) send = null },
    },
  }
}
