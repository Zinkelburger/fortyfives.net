// Cards travel between the table and the hands. The server only sends whole
// snapshots, so every move is read off the page: where each card was just
// before a LiveView patch and where it is after it.
//
//   - Cards that stay in your hand slide from their old place to the new one
//     (FLIP on the real buttons, so they stay tappable throughout).
//   - Cards new to your hand come from the middle of the table: the deal and
//     the kitty. They are the real buttons too. A dealt hand cannot be
//     played yet and passes over the bid keys on the way, so it takes no
//     taps until it lands; the kitty can be tapped as it comes. The cards
//     dealt back after the keep come from the dealer's pack instead, on the
//     deal's own schedule (deal.mjs).
//   - Cards that leave your hand without reaching the trick (the discard)
//     rise toward the table and fade.
//   - A card that lands in the trick comes from your hand or from its
//     player's seat; when the trick is taken its cards go to the winner.
//
// Anything that crosses from one part of the table to another is drawn by a
// copy ("ghost") in a layer of its own over the page, so it is never hidden
// behind the hand panel. Ghosts carry no ids or card attributes and ignore
// the pointer. Only transform and opacity are animated (and pointer-events
// held off, for a dealt card arriving in the hand).

import {preloadCards} from './card_preload.mjs'

export const TIMING = {
  enter: 380, // a card arriving in the hand
  stagger: 55, // between cards arriving together
  afterDiscard: 160, // dealt-back cards wait for the discards to clear
  move: 300, // a card shifting within the hand
  resume: 220, // a shift interrupted by the next patch
  play: 260, // your card to the trick
  arrive: 260, // another player's card to the trick
  discard: 280, // a discarded card leaving
  sweep: 320, // the taken trick to its winner
}

const ARRIVE = 'cubic-bezier(.16, 1, .3, 1)'
const LEAVE = 'cubic-bezier(.4, 0, .7, .4)'
const SWEEP = 'cubic-bezier(.45, 0, .2, 1)'
const ID = 'card-motion'

// ---- Geometry -------------------------------------------------------------

export const center = r => ({x: r.x + r.w / 2, y: r.y + r.h / 2})
const shown = r => (r && r.w > 0 && r.h > 0 ? r : null)

// A transform that puts an element whose resting box is `to` (with its own
// resting transform `base`, e.g. a selected card's lift) over `from`.
// Scaling sits after `base` so it acts about the element's own centre.
export function flipTransform(from, to, base = '', scale = from.w / to.w) {
  const a = center(from), b = center(to)
  const dx = round(a.x - b.x), dy = round(a.y - b.y)
  return `translate(${dx}px, ${dy}px)${base ? ' ' + base : ''} scale(${round(scale, 3)})`
}

// A transform taking a box from `from` to a point, at a given scale.
export function travelTransform(from, point, scale) {
  const a = center(from)
  return `translate(${round(point.x - a.x)}px, ${round(point.y - a.y)}px) scale(${scale})`
}

// A box of the given size centred on a point.
export const around = (point, size) => ({x: point.x - size.w / 2, y: point.y - size.h / 2, w: size.w, h: size.h})

const round = (n, places = 1) => Math.round(n * 10 ** places) / 10 ** places

function moved(a, b) {
  const p = center(a), q = center(b)
  return Math.abs(p.x - q.x) > 0.5 || Math.abs(p.y - q.y) > 0.5 || Math.abs(a.w - b.w) > 0.5
}

// The table's middle: the trick, or the area above the hand while bidding
// (there is no trick yet). When the eight cards to keep take the whole width
// in landscape the table is hidden, and the place it had a moment ago serves.
function tableBox(after, before) {
  return shown(after.table) || shown(after.stage) || shown(before?.table) || shown(before?.stage)
}

// Where dealt cards come from.
export function dealSource(after, before = null) {
  const r = tableBox(after, before)
  if (r) return center(r)
  const hand = shown(after.handPanel)
  return hand ? center(hand) : null
}

// A discarded card rises most of the way toward the table before it is gone.
export function discardPoint(from, after, before = null) {
  const c = center(from)
  const r = tableBox(after, before)
  if (!r) return {x: c.x, y: c.y - from.h * 1.2}
  const t = center(r)
  return {x: c.x + (t.x - c.x) * 0.6, y: c.y + (t.y - c.y) * 0.6}
}

// The winner of a trick: a seat's name, or your own hand panel.
export function seatPoint(pos, before, after) {
  if (pos == null) return null
  if (pos === 0) {
    const hand = shown(after.handPanel) || shown(before.handPanel)
    return hand ? {x: hand.x + hand.w / 2, y: hand.y + Math.min(hand.h / 4, 30)} : null
  }
  const seat = shown(after.seats[pos]) || shown(before.seats[pos])
  return seat ? center(seat) : null
}

// ---- Planning ------------------------------------------------------------

// The moves between two readings of the table (see readTable). `running`
// holds the keys of hand cards still shifting from an earlier patch; their
// `before` box is where they are now, mid-flight, so they carry on from
// there. Every step names the box it starts from and the box it ends in.
export function planMotion(before, after, running = new Set()) {
  if (!before || !after) return []
  const steps = []
  const wasHeld = new Map(before.hand.map(card => [card.value, card]))
  const isHeld = new Set(after.hand.map(card => card.value))
  const handChanged = after.hand.length !== before.hand.length || after.hand.some(card => !wasHeld.has(card.value))
  // The eight cards to keep get a layout of their own; leaving it moves the
  // hand even before the hand itself is patched.
  const regrouped = handChanged || (before.layout ?? '') !== (after.layout ?? '')
  const wasPlayed = new Map(before.slots.filter(s => s.value).map(s => [s.pos, s]))
  const isPlayed = new Map(after.slots.filter(s => s.value).map(s => [s.pos, s]))
  const reachesTable = new Set([...isPlayed.values()].map(s => s.value))

  let discards = 0
  for (const card of before.hand) {
    if (isHeld.has(card.value) || reachesTable.has(card.value) || !shown(card.img?.rect)) continue
    discards++
    steps.push({
      kind: 'discard', key: `hand:${card.value}`, value: card.value,
      from: card.img.rect, src: card.img.src, look: card.img.look,
      to: discardPoint(card.img.rect, after, before),
    })
  }

  const source = dealSource(after, before)
  let entering = 0
  for (const card of after.hand) {
    const key = `hand:${card.value}`
    const was = wasHeld.get(card.value)
    if (!shown(card.rect)) continue
    if (was) {
      const resuming = running.has(key)
      if (!shown(was.rect) || !(resuming || (regrouped && moved(was.rect, card.rect)))) continue
      steps.push({
        kind: 'move', key, value: card.value, from: was.rect, to: card.rect,
        fromOpacity: was.opacity, base: card.transform, opacity: card.opacity,
        duration: resuming && !regrouped ? TIMING.resume : TIMING.move,
      })
    } else if (source && !card.dealt) {
      steps.push({
        kind: 'enter', key, value: card.value, from: around(source, card.rect), to: card.rect,
        base: card.transform, opacity: card.opacity,
        delay: (discards ? TIMING.afterDiscard : 0) + entering++ * TIMING.stagger,
      })
    }
  }

  const positions = new Set([...wasPlayed.keys(), ...isPlayed.keys()])
  for (const pos of [...positions].sort()) {
    const was = wasPlayed.get(pos), is = isPlayed.get(pos)
    if (was && was.value !== is?.value && shown(was.rect)) {
      steps.push({
        kind: 'sweep', key: `slot:${pos}:${was.value}`, pos, value: was.value,
        from: was.rect, src: was.src, look: was.look,
        to: seatPoint(before.winner, before, after),
      })
    }
    if (is && is.value !== was?.value && shown(is.rect)) {
      const fromHand = pos === 0 && wasHeld.get(is.value)
      const handBox = fromHand && shown(fromHand.img?.rect)
      const seat = handBox ? null : seatPoint(pos, before, after)
      steps.push({
        kind: handBox ? 'play' : 'arrive', key: `slot:${pos}:${is.value}`, pos, value: is.value,
        from: handBox || (seat && around(seat, is.rect)), fromLook: handBox ? fromHand.img.look : null,
        to: is.rect, src: is.src, look: is.look,
      })
    }
  }
  return steps
}

// Motion only follows a real change of the game seen live: not a first
// render, a reconnect, a hidden tab, or anything behind an open dialog.
export function canAnimate({reduced, hidden, connected, quiet, dialog, supported}) {
  return supported && connected && !reduced && !hidden && !quiet && !dialog
}

// ---- Reading the page ----------------------------------------------------

const box = el => {
  const r = el.getBoundingClientRect()
  return {x: r.left, y: r.top, w: r.width, h: r.height}
}

function look(el, view) {
  const s = view.getComputedStyle(el)
  return {
    opacity: parseFloat(s.opacity),
    radius: s.borderRadius,
    background: s.backgroundColor,
    filter: s.filter,
    shadow: s.boxShadow,
    outline: s.outlineStyle !== 'none' ? `${s.outlineWidth} ${s.outlineStyle} ${s.outlineColor}` : '',
    outlineOffset: s.outlineOffset,
  }
}

// Where every card on the table is, as plain data.
export function readTable(doc) {
  const view = doc.defaultView
  const optionalBox = el => (el ? box(el) : null)
  const hand = [...doc.querySelectorAll('#player-hand button[data-card]')].map(button => {
    const s = view.getComputedStyle(button)
    const img = button.querySelector('img')
    return {
      value: button.dataset.card,
      // The deal after the keep brings this card itself (deal.mjs).
      dealt: button.hasAttribute('data-deal-at'),
      rect: box(button),
      transform: s.transform === 'none' ? '' : s.transform,
      opacity: parseFloat(s.opacity),
      img: img && {rect: box(img), src: img.currentSrc || img.src, look: look(img, view)},
    }
  })
  const slots = [...doc.querySelectorAll('#table .trick-slot')].flatMap(slot => {
    const match = /^seat-(\d)$/.exec(slot.id)
    if (!match) return []
    const img = slot.querySelector('img')
    return [{
      pos: Number(match[1]),
      value: img?.getAttribute('phx-value-card') || null,
      rect: optionalBox(img),
      src: img ? img.currentSrc || img.src : null,
      look: img ? look(img, view) : null,
    }]
  })
  const winner = /^seat-(\d)$/.exec(doc.querySelector('#table .trick-slot.trick-winner')?.id || '')
  const seats = {}
  for (const chip of doc.querySelectorAll('.seat-chip[id^="seat-chip-"]')) {
    seats[Number(chip.id.slice('seat-chip-'.length))] = box(chip)
  }
  return {
    hand, slots, seats,
    winner: winner ? Number(winner[1]) : null,
    handPanel: optionalBox(doc.getElementById('player-hand')),
    table: optionalBox(doc.getElementById('table')),
    stage: optionalBox(doc.querySelector('#game-play-area .phase-area')),
    layout: doc.getElementById('game-play-area')?.className || '',
  }
}

// ---- The hook ------------------------------------------------------------

// The table is read around every LiveView patch, not in the hook's own
// beforeUpdate/updated: while the hand's pushEvent (a keep, a play) awaits
// its reply, LiveView holds back changes to #player-hand and applies them
// later in a patch of that element alone, which an ancestor's hook never
// sees. LiveSocket's dom callbacks see both kinds (see app.js).
let active = null

export const cardMotionPatches = {
  onPatchStart(container) { active?.patchStart(container) },
  onPatchEnd(container) { active?.patchEnd(container) },
}

// On #game-play-area, which holds both the trick and the hand and stays put
// through every phase, so the deal after the scores is a patch like any
// other. It also starts the card preload that element used to carry.
export const CardMotion = {
  mounted() {
    preloadCards()
    this.flips = new Map() // hand card key -> its running Animation
    this.ghosts = new Set() // {node, animations, timer}
    this.quiet = false
    this.reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)')
    // A new viewport makes every box stale: land everything at once.
    this.settle = () => this.stop()
    window.addEventListener('resize', this.settle)
    // Lets the stylesheet drop its own entrance for played cards.
    document.documentElement.setAttribute('data-card-motion', '')
    active = this
  },
  patchStart(container) {
    this.before = null
    if (!container?.contains || !(container.contains(this.el) || this.el.contains(container))) return
    // A rejoin's patch arrives while the view is still marked as loading;
    // reading nothing then means it is not animated.
    if (this.live()) this.before = readTable(document)
    else this.stop()
  },
  // After every hook in the patch has run (the hand has re-applied its
  // selection) and before the browser paints the patched page.
  patchEnd() {
    const before = this.before
    this.before = null
    if (before) this.animate(before)
  },
  disconnected() {
    this.quiet = true
    this.stop()
  },
  reconnected() {
    this.quiet = false
  },
  destroyed() {
    // After Next game the new table's hook can be mounted before this one
    // is destroyed (LiveView waits for the old view's leave): what it set
    // is then not this one's to clear.
    const current = active === this
    if (current) active = null
    this.stop()
    window.removeEventListener('resize', this.settle)
    if (current) document.documentElement.removeAttribute('data-card-motion')
    this.layer?.remove()
    this.layer = null
  },

  live() {
    return canAnimate({
      supported: typeof this.el.animate === 'function',
      connected: !!this.el.closest('.phx-connected'),
      reduced: !!this.reduced?.matches,
      hidden: document.visibilityState === 'hidden',
      quiet: this.quiet,
      dialog: !!document.querySelector('dialog[open]'),
    })
  },

  animate(before) {
    if (!this.el.isConnected) return
    const running = new Set(this.flips.keys())
    // Cards this patch caught on their way in from the table.
    const landing = new Set([...this.flips].filter(([, animation]) => animation.landing).map(([key]) => key))
    for (const animation of this.flips.values()) animation.cancel()
    this.flips.clear()
    if (!this.live()) return
    for (const step of planMotion(before, readTable(document), running)) this.run(step, landing.has(step.key))
  },

  run(step, landing = false) {
    switch (step.kind) {
      case 'move': return this.handCard(step, [
        {transform: flipTransform(step.from, step.to, step.base), opacity: step.fromOpacity},
        {transform: step.base || 'none', opacity: step.opacity},
      ], {duration: step.duration, easing: ARRIVE}, landing)
      case 'enter': return this.handCard(step, [
        {transform: flipTransform(step.from, step.to, step.base, 0.55), opacity: 0, offset: 0},
        {opacity: step.opacity, offset: 0.3},
        {transform: step.base || 'none', opacity: step.opacity, offset: 1},
      ], {duration: TIMING.enter, delay: step.delay, easing: ARRIVE}, true)
      case 'play':
        // The trick can be patched before the hand is (see above): the card
        // stays out of sight in the hand until LiveView removes it there.
        document.getElementById(`card-button-${step.value}`)
          ?.animate([{opacity: 0}, {opacity: 0}], {duration: TIMING.play, fill: 'forwards'})
        return this.toSlot(step, [
        {transform: flipTransform(step.from, step.to), opacity: step.fromLook.opacity},
        {transform: 'none', opacity: step.look.opacity},
      ], TIMING.play)
      case 'arrive': return this.toSlot(step, [
        {transform: step.from ? flipTransform(step.from, step.to, '', 0.5) : 'scale(.8)', opacity: 0},
        {opacity: step.look.opacity, offset: 0.4},
        {transform: 'none', opacity: step.look.opacity},
      ], TIMING.arrive)
      case 'discard': return this.ghost(step.src, step.from, step.look, [
        {transform: 'none', opacity: step.look.opacity},
        {opacity: step.look.opacity, offset: 0.3},
        {transform: travelTransform(step.from, step.to, 0.8), opacity: 0},
      ], {duration: TIMING.discard, easing: LEAVE})
      case 'sweep': return this.ghost(step.src, step.from, step.look, [
        {transform: 'none', opacity: step.look.opacity},
        {opacity: step.look.opacity, offset: 0.55},
        {transform: step.to ? travelTransform(step.from, step.to, 0.5) : 'scale(.9)', opacity: 0},
      ], {duration: TIMING.sweep, easing: SWEEP})
    }
  },

  // The real card button, so it can be tapped wherever it is. Except a
  // disabled one on its way in from the table (`landing`, the deal): it
  // crosses the bid keys, and a press on a disabled button is no click
  // anywhere, so a tap meant for the key under it would be lost. It takes
  // no taps until it has landed, even if a patch meanwhile turns the rest
  // of its way into a shift. A card that can be tapped (the kitty, in the
  // keep) keeps its taps all the way.
  handCard(step, keyframes, timing, landing = false) {
    const el = document.getElementById(`card-button-${step.value}`)
    if (!el) return
    const frames = landing && el.disabled ? keyframes.map(frame => ({...frame, pointerEvents: 'none'})) : keyframes
    const animation = el.animate(frames, {...timing, fill: 'backwards'})
    animation.id = ID
    animation.landing = landing
    this.flips.set(step.key, animation)
    const done = () => { if (this.flips.get(step.key) === animation) this.flips.delete(step.key) }
    animation.onfinish = animation.oncancel = done
  },

  // A copy travels to the trick while the card already there waits unseen;
  // both end together, in the same frame.
  toSlot(step, keyframes, duration) {
    const card = document.getElementById(`seat-${step.pos}`)?.querySelector('img')
    if (!card) return
    const hide = card.animate([{opacity: 0}, {opacity: 0}], {duration})
    hide.id = ID
    this.ghost(step.src, step.to, step.look, keyframes, {duration, easing: ARRIVE}, hide)
  },

  ghost(src, rect, look, keyframes, timing, hide = null) {
    const node = document.createElement('img')
    node.src = src
    node.alt = ''
    node.draggable = false
    node.className = 'card-motion-ghost'
    node.setAttribute('aria-hidden', 'true')
    Object.assign(node.style, {
      position: 'absolute', left: `${rect.x}px`, top: `${rect.y}px`,
      width: `${rect.w}px`, height: `${rect.h}px`, margin: '0', padding: '0',
      boxSizing: 'border-box', pointerEvents: 'none', userSelect: 'none',
      borderRadius: look.radius, backgroundColor: look.background,
      filter: look.filter, boxShadow: look.shadow, opacity: String(look.opacity),
      outline: look.outline, outlineOffset: look.outlineOffset,
      willChange: 'transform, opacity',
    })
    this.ensureLayer().appendChild(node)
    const animation = node.animate(keyframes, {...timing, fill: 'forwards'})
    animation.id = ID
    const ghost = {node, animations: [animation, hide].filter(Boolean)}
    const remove = () => this.dropGhost(ghost)
    animation.finished.then(remove, remove)
    // In case the animation never runs to its end (a frozen tab).
    ghost.timer = setTimeout(remove, (timing.delay || 0) + timing.duration + 2500)
    this.ghosts.add(ghost)
  },

  dropGhost(ghost) {
    if (!this.ghosts.delete(ghost)) return
    clearTimeout(ghost.timer)
    ghost.node.remove()
    for (const animation of ghost.animations) if (animation.playState !== 'finished') animation.cancel()
    if (this.layer && !this.ghosts.size) { this.layer.remove(); this.layer = null }
  },

  ensureLayer() {
    if (this.layer?.isConnected) return this.layer
    const layer = document.createElement('div')
    layer.className = 'card-motion-layer'
    layer.setAttribute('aria-hidden', 'true')
    Object.assign(layer.style, {
      position: 'fixed', inset: '0', overflow: 'hidden', pointerEvents: 'none', zIndex: '40',
    })
    document.body.appendChild(layer)
    return (this.layer = layer)
  },

  // Every card to its resting place, every copy gone.
  stop() {
    for (const animation of this.flips?.values() || []) animation.cancel()
    this.flips?.clear()
    for (const ghost of [...(this.ghosts || [])]) this.dropGhost(ghost)
  },
}
