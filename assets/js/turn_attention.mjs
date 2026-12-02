// Draws a player back to the table when it is their turn to bid, keep or
// play. The server marks the turn line (data-your-turn) only while the seat
// is theirs to act and no bot holds it; the bar easing in behind the line
// and the lit hand are plain CSS on that attribute, with no flash. This hook
// adds the tab title, and lets a new message on the line slide in rather
// than swap.

export const YOUR_TURN_TITLE = 'Your turn | Forty Fives'

// The title to show: ours on your turn, otherwise whatever LiveView set.
export function titleFor(onTurn, base) {
  return onTurn ? YOUR_TURN_TITLE : base
}

// A new message on the turn line comes up into place.
export const MESSAGE = {
  frames: [{opacity: 0.01, transform: 'translateY(5px)'}, {opacity: 1, transform: 'none'}],
  timing: {duration: 260, easing: 'cubic-bezier(.16, 1, .3, 1)'},
}

// The table whose hook owns the tab title. After Next game the new table's
// hook can be mounted before the old one is destroyed.
let owner = null

export const TurnAttention = {
  mounted() {
    owner = this
    this.doc = this.el.ownerDocument
    this.win = this.doc.defaultView
    this.still = this.win.matchMedia?.('(prefers-reduced-motion: reduce)')
    this.onTurn = false
    this.base = this.doc.title
    this.message = this.text()
    // LiveView writes the title on mount, reconnect and any page_title
    // change. Whatever it writes becomes the base, and ours goes back on top.
    const Observer = this.win.MutationObserver
    const titleEl = this.doc.querySelector('title')
    if (Observer && titleEl) {
      this.observer = new Observer(() => this.syncTitle())
      this.observer.observe(titleEl, {childList: true, characterData: true, subtree: true})
    }
    this.refresh()
  },
  updated() { this.refresh() },
  reconnected() { this.refresh() },
  destroyed() {
    this.observer?.disconnect()
    this.animation?.cancel()
    this.onTurn = false
    this.syncTitle()
    if (owner === this) owner = null
  },
  refresh() {
    this.onTurn = this.el.dataset.yourTurn === 'true'
    const message = this.text()
    if (message !== this.message) {
      this.message = message
      if (message) this.slideIn()
    }
    this.syncTitle()
  },
  text() {
    return this.el.querySelector?.('.turn-text')?.textContent.trim() || ''
  },
  // Only the current table's hook writes the title: two of them, one on
  // turn and one not, would each undo the other's write for ever.
  syncTitle() {
    if (owner !== this) return
    const current = this.doc.title
    if (current !== YOUR_TURN_TITLE) this.base = current
    const wanted = titleFor(this.onTurn, this.base)
    if (current !== wanted) this.doc.title = wanted
  },
  slideIn() {
    const line = this.el.querySelector?.('.turn-text')
    if (this.still?.matches || this.doc.hidden || typeof line?.animate !== 'function') return
    this.animation?.cancel()
    this.animation = line.animate(MESSAGE.frames, MESSAGE.timing)
  },
}
