// Remembers, in this browser, which of the table's steps (bid, keep, play)
// a player has been shown, so the numbered marks come up once and not in
// every game, and whether a hand has been played here ("hand"): the first
// hand of a browser's first game shows every step. The server decides when
// to show them; this only tells it what was shown before and keeps what it
// reports as done.

export const KEY = 'ff-steps-v1'
const KINDS = ['bid', 'keep', 'play', 'hand']

// What is stored, as a list of known kinds. Anything unreadable is nothing.
export function read(storage) {
  try {
    const seen = JSON.parse(storage.getItem(KEY) || '[]')
    return Array.isArray(seen) ? KINDS.filter(kind => seen.includes(kind)) : []
  } catch (_error) {
    return []
  }
}

// Adds `kind`; storage that refuses (private browsing, a full quota) only
// means the marks may be shown again.
export function remember(storage, kind) {
  if (!KINDS.includes(kind)) return
  try {
    storage.setItem(KEY, JSON.stringify([...new Set([...read(storage), kind])]))
  } catch (_error) { /* shown again next time */ }
}

export const CoachMemory = {
  mounted() {
    this.report()
    this.handleEvent('coach_done', ({kind, kinds}) => {
      for (const done of kinds || [kind]) remember(this.storage(), done)
    })
  },
  reconnected() { this.report() },
  storage() { return window.localStorage },
  report() {
    let seen = []
    try { seen = read(this.storage()) } catch (_error) { /* storage blocked */ }
    this.pushEvent('coach_seen', {seen})
  },
}
