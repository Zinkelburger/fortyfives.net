// Draws a player back to the table when it is their turn to bid, keep or
// play. The server marks the turn line (data-your-turn) only while the seat
// is theirs to act and no bot holds it; the bright bar and the lit hand are
// plain CSS on that attribute. This hook adds what CSS cannot: one pulse on
// the way into the turn (or on coming back to a hidden tab while it lasts)
// and the tab title.

export const YOUR_TURN_TITLE = 'Your turn | Forty Fives'

const ACCENT = '129, 203, 248'
const EASE_OUT = 'cubic-bezier(.25, .7, .35, 1)'

// The title to show: ours on your turn, otherwise whatever LiveView set.
export function titleFor(onTurn, base) {
  return onTurn ? YOUR_TURN_TITLE : base
}

// One brief pulse: the bar lights up white, swells a little and settles
// into the accent as a ring leaves it; the hand's border rings with it.
// Never a loop.
export const PULSE = {
  bar: [
    {transform: 'scale(1)', backgroundColor: '#f0f7fc', boxShadow: `0 0 0 0 rgba(${ACCENT}, .9)`},
    {transform: 'scale(1.04)', boxShadow: `0 0 0 5px rgba(${ACCENT}, .6)`, offset: 0.18},
    {transform: 'scale(1)', backgroundColor: `rgb(${ACCENT})`, boxShadow: `0 0 0 16px rgba(${ACCENT}, 0)`},
  ],
  hand: [
    {boxShadow: `0 0 0 1px rgb(${ACCENT}), 0 0 0 0 rgba(${ACCENT}, .7)`},
    {boxShadow: `0 0 0 1px rgb(${ACCENT}), 0 0 0 6px rgba(${ACCENT}, .4)`, offset: 0.2},
    {boxShadow: `0 0 0 1px rgb(${ACCENT}), 0 0 0 16px rgba(${ACCENT}, 0)`},
  ],
  timing: {duration: 900, easing: EASE_OUT},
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
    this.pending = false
    this.base = this.doc.title
    this.onVisible = () => {
      if (this.doc.hidden || !this.pending) return
      this.pending = false
      if (this.onTurn) this.pulse()
    }
    this.doc.addEventListener('visibilitychange', this.onVisible)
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
    this.doc.removeEventListener('visibilitychange', this.onVisible)
    this.animations?.forEach(a => a.cancel())
    this.onTurn = false
    this.syncTitle()
    if (owner === this) owner = null
  },
  refresh() {
    const onTurn = this.el.dataset.yourTurn === 'true'
    const began = onTurn && !this.onTurn
    this.onTurn = onTurn
    if (!onTurn) this.pending = false
    if (began) {
      if (this.doc.hidden) this.pending = true
      else this.pulse()
    }
    this.syncTitle()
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
  pulse() {
    if (this.still?.matches || typeof this.el.animate !== 'function') return
    this.animations?.forEach(a => a.cancel())
    const hand = this.doc.querySelector('.game-live .hand-panel')
    this.animations = [this.el.animate(PULSE.bar, {...PULSE.timing, pseudoElement: '::before'})]
    if (hand?.animate) this.animations.push(hand.animate(PULSE.hand, PULSE.timing))
  },
}
