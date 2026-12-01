// The deal after the keep. The server sends one schedule (Deal.plan in
// lib/website_45s_v3/game/deal.ex): when each card leaves the pack and for
// whom, and holds the bidder's lead until the last one has landed. This
// plays that schedule on the page:
//
//   - Each card leaves the dealer's pack face down and slides to its
//     player's place, one after another, with a beat between players.
//   - A card for another player joins the row of their hand on the table;
//     a card for you slides to its place in your hand and turns over.
//   - The count each player kept lights up while their cards come.
//   - Once the last card is down the hands are picked up: the table is
//     clear again for the first lead.
//
// Everything is timed from when the deal began (the server's `elapsed`),
// so a page that joins halfway shows the deal from where it is. The cards
// themselves are always there: without scripts, with reduced motion's
// fades, or after a resize, they simply show. Only transform and opacity
// are animated, and a copy of each card travels in a layer of its own, as
// in card_motion.mjs. The layer is inside the table, under the counts kept,
// so a card in flight passes beneath them; the table sits over your hand
// while the deal is on, so a card for you still lands over its place.

export const DEAL = {
  turn: 80, // the face-down card closing over its place in your hand
  open: 120, // your card opening face up
  out: 320, // the hands picked up at the end
  fade: 120, // a card appearing, with reduced motion
}

const THROW = 'cubic-bezier(.16, 1, .3, 1)'
const OPEN = 'cubic-bezier(.2, .8, .3, 1)'
const LIFT = 'cubic-bezier(.4, 0, .7, .4)'
const ACCENT = '#81cbf8'

// ---- Geometry --------------------------------------------------------------

const box = el => {
  const r = el.getBoundingClientRect()
  return {x: r.left + r.width / 2, y: r.top + r.height / 2, w: el.offsetWidth, h: el.offsetHeight}
}

const round = (n, places = 1) => Math.round(n * 10 ** places) / 10 ** places

// An element's own rotation (its fan angle), without the translation that
// its transform origin adds: the copy is placed by its centre instead.
export function turnOf(transform) {
  const m = /^matrix\(([^)]+)\)$/.exec(transform || '')
  if (!m) return 'none'
  const [a, b, c, d] = m[1].split(',').map(Number)
  return `matrix(${round(a, 4)}, ${round(b, 4)}, ${round(c, 4)}, ${round(d, 4)}, 0, 0)`
}

// Where a copy of a card resting at `to` starts: over the pack, at the
// pack's size, a little turned the way the dealer's wrist throws it.
export function fromPack(pack, to, spin) {
  const dx = round(pack.x - to.x), dy = round(pack.y - to.y)
  return `translate(${dx}px, ${dy}px) rotate(${spin}deg) scale(${round(pack.w / to.w, 3)})`
}

// Throws alternate their spin a little, so a run of cards does not move as one.
export const spinFor = n => (n % 2 ? 1 : -1) * (6 + (n * 7) % 5)

// The times each place is dealt to: its first throw to the last landing.
export function windows(throws, flight) {
  const out = new Map()
  for (const {key, at} of throws) {
    const w = out.get(key)
    out.set(key, w ? {from: Math.min(w.from, at), to: Math.max(w.to, at + flight)} : {from: at, to: at + flight})
  }
  return out
}

// ---- The hook ----------------------------------------------------------------

// The hand can be patched after the table (card_motion.mjs explains why):
// every patch looks again for dealt cards not yet seen.
let active = null

export const dealPatches = {
  onPatchEnd() { active?.scan() },
}

// On #deal-clock, which is on the page only while the deal is shown.
export const Deal = {
  mounted() {
    const data = this.el.dataset
    this.total = Number(data.total)
    this.flight = Number(data.flight)
    this.back = data.back
    this.t0 = performance.now() - Number(data.elapsed)
    this.seen = new WeakSet()
    this.animations = []
    this.ghosts = new Set()
    this.lit = new Set()
    this.reduced = !!window.matchMedia?.('(prefers-reduced-motion: reduce)').matches
    this.settle = () => this.finish()
    window.addEventListener('resize', this.settle)
    active = this
    // Nothing to play: a hidden tab, or a deal already over.
    this.still = typeof this.el.animate !== 'function' || document.visibilityState === 'hidden' ||
      this.now() >= this.total
    if (this.still) return
    this.scan()
    this.end()
  },
  destroyed() {
    if (active === this) active = null
    window.removeEventListener('resize', this.settle)
    this.finish()
  },

  now() { return performance.now() - this.t0 },

  // Starts every dealt card on the page that has not been started yet.
  scan() {
    if (this.still || !this.el.isConnected) return
    const packEl = document.querySelector('#deal-pack .deal-card:last-child')
    const pack = packEl ? box(packEl) : null
    const fresh = [...document.querySelectorAll('[data-deal-at]')].filter(el => !this.seen.has(el))
    if (!fresh.length) return
    const throws = []
    for (const el of fresh) {
      this.seen.add(el)
      const at = Number(el.dataset.dealAt)
      const mine = el.classList.contains('card-button')
      const spot = mine ? document.querySelector('.slot-0 .deal-spot') : el.closest('.deal-spot')
      throws.push({key: spot, at})
      if (mine) this.toHand(el, at, pack)
      else this.toSeat(el, at, pack)
    }
    for (const [spot, w] of windows(throws, this.flight)) this.light(spot, w)
    this.packDone()
  },

  // A card to the row of another player's hand.
  toSeat(el, at, pack) {
    const land = at + this.flight
    if (this.reduced || !pack) {
      this.play(el, [{opacity: 0}, {opacity: 1}], {duration: DEAL.fade, delay: land - this.now(), fill: 'backwards'})
      return
    }
    const to = box(el)
    const turn = turnOf(getComputedStyle(el).transform)
    // The card in the row waits unseen until its copy lands on it.
    this.play(el, [{opacity: 0}, {opacity: 0}], {duration: land, delay: -this.now()})
    this.ghost(to, [
      {transform: fromPack(pack, to, spinFor(at / 100)), opacity: 0, offset: 0},
      {opacity: 1, offset: .06},
      {transform: turn, opacity: 1, offset: 1},
    ], {duration: this.flight, delay: at - this.now(), easing: THROW})
  },

  // A card to your hand: it slides face down to its place, closes over it,
  // and your card opens face up there.
  toHand(el, at, pack) {
    const img = el.querySelector('img') || el
    const base = getComputedStyle(el).transform
    const lift = base === 'none' ? '' : base + ' '
    const land = at + this.flight
    if (this.reduced || !pack) {
      this.play(el, [{opacity: 0}, {opacity: 1}], {duration: DEAL.fade, delay: land - this.now(), fill: 'backwards'})
      return
    }
    const to = box(img)
    const travel = this.flight / (this.flight + DEAL.turn)
    this.ghost(to, [
      {transform: fromPack(pack, to, spinFor(at / 100)), opacity: 0, offset: 0},
      {opacity: 1, offset: .06 * travel},
      {transform: 'none', opacity: 1, offset: travel, easing: 'ease-in'},
      {transform: 'scaleX(0)', opacity: 1, offset: 1},
    ], {duration: this.flight + DEAL.turn, delay: at - this.now(), easing: THROW})
    this.play(el, [
      {transform: `${lift}scaleX(0)`, opacity: 1, offset: 0},
      {transform: `${lift}scaleX(1)`, opacity: 1, offset: 1},
    ], {duration: DEAL.open, delay: land + DEAL.turn - this.now(), easing: OPEN, fill: 'backwards'})
    // Unseen until it opens (fill: backwards keeps it closed until then).
    this.play(el, [{opacity: 0}, {opacity: 0}], {duration: land + DEAL.turn, delay: -this.now()})
  },

  // The count a player kept, lit while their cards come.
  light(spot, {from, to}) {
    const pill = spot?.querySelector('.deal-kept')
    if (!pill || this.lit.has(pill)) return
    this.lit.add(pill)
    const duration = to - from + 160
    const on = this.reduced ? {borderColor: ACCENT} : {borderColor: ACCENT, transform: 'scale(1.08)'}
    this.play(pill, [{}, {...on, offset: .12}, {...on, offset: .82}, {}],
      {duration, delay: from - this.now(), easing: 'ease-out'})
  },

  // The rest of the pack is set aside once its last card is thrown.
  packDone() {
    const pack = document.getElementById('deal-pack')
    if (!pack || this.packFaded) return
    const last = Math.max(0, ...[...document.querySelectorAll('[data-deal-at]')].map(el => Number(el.dataset.dealAt)))
    this.packFaded = true
    this.play(pack, [{opacity: 1}, {opacity: 0}],
      {duration: 240, delay: last + 60 - this.now(), easing: LIFT, fill: 'forwards'})
  },

  // The hands picked up as the deal ends; the server then clears the table.
  // Started only when it is due: Chrome lifts an element with an animation
  // waiting on it into a layer of its own, and a place lifted that way would
  // carry its count kept under the cards in flight.
  end() {
    const start = this.total - DEAL.out
    const run = () => {
      if (this.still) return
      for (const spot of document.querySelectorAll('.deal-spot')) {
        const keyframes = this.reduced
          ? [{opacity: 1}, {opacity: 0}]
          : [{opacity: 1, transform: 'none'}, {opacity: 0, transform: 'translateY(-4%) scale(.94)'}]
        this.play(spot, keyframes, {duration: DEAL.out, delay: start - this.now(), easing: LIFT, fill: 'forwards'})
      }
    }
    const wait = start - this.now()
    if (wait > 0) this.endTimer = setTimeout(run, wait)
    else run()
  },

  play(el, keyframes, timing) {
    const animation = el.animate(keyframes, timing)
    this.animations.push(animation)
    return animation
  },

  ghost(to, keyframes, timing) {
    const node = document.createElement('img')
    node.src = this.back
    node.alt = ''
    node.draggable = false
    node.className = 'deal-ghost'
    node.setAttribute('aria-hidden', 'true')
    const layer = this.ensureLayer()
    const origin = layer.getBoundingClientRect()
    Object.assign(node.style, {
      position: 'absolute', left: `${to.x - origin.left - to.w / 2}px`, top: `${to.y - origin.top - to.h / 2}px`,
      width: `${to.w}px`, height: `${to.h}px`, margin: '0', pointerEvents: 'none', userSelect: 'none',
      borderRadius: `${Math.max(3, to.w * .06)}px`,
      boxShadow: '0 2px 3px #0007, 0 10px 18px -6px #000b',
      willChange: 'transform, opacity',
    })
    layer.appendChild(node)
    const animation = node.animate(keyframes, {...timing, fill: 'both'})
    const ghost = {node, animation}
    const remove = () => this.dropGhost(ghost)
    animation.finished.then(remove, remove)
    // In case the animation never runs to its end (a frozen tab).
    ghost.timer = setTimeout(remove, Math.max(0, timing.delay) + timing.duration + 2500)
    this.ghosts.add(ghost)
  },

  dropGhost(ghost) {
    if (!this.ghosts.delete(ghost)) return
    clearTimeout(ghost.timer)
    ghost.node.remove()
    if (this.layer && !this.ghosts.size && !this.layer.id) { this.layer.remove(); this.layer = null }
  },

  ensureLayer() {
    if (this.layer?.isConnected) return this.layer
    // The table's own layer, under the counts kept; the page's top layer
    // only if the table has none.
    const own = document.getElementById('deal-layer')
    if (own) return (this.layer = own)
    const layer = document.createElement('div')
    layer.className = 'deal-layer'
    layer.setAttribute('aria-hidden', 'true')
    Object.assign(layer.style, {position: 'fixed', inset: '0', overflow: 'hidden', pointerEvents: 'none', zIndex: '40'})
    document.body.appendChild(layer)
    return (this.layer = layer)
  },

  // Every card in its place, every copy gone.
  finish() {
    this.still = true
    clearTimeout(this.endTimer)
    for (const animation of this.animations) animation.cancel()
    this.animations = []
    for (const ghost of [...this.ghosts]) {
      ghost.animation.cancel()
      this.dropGhost(ghost)
    }
    if (!this.layer?.id) this.layer?.remove()
    this.layer = null
  },
}
