// The table between one phase and the next. LiveView swaps whole parts of
// the table at once (the bid keys for the trick, the trick and the hand for
// the score sheet, the sheet for the next deal); without this each swap is a
// cut. Read around every patch, as card_motion.mjs does:
//
//   - A part the patch took away leaves as a copy of itself, at the place it
//     had, fading out. The copy sits in a layer over the page that rebuilds
//     the chain of boxes the part was in, so it looks as it did.
//   - A part the patch brought in fades in once the leaving one is mostly
//     gone; parts that stay (the header, the seats from bid to trick) stay
//     still.
//   - The score sheet of a hand comes in, the totals count up from the hand
//     before and the hand's points are stamped beside them; a set wobbles.
//   - A figure in the top bar that changes rolls in.
//
// Cards that travel (the deal, the trick, the sweep) are card_motion.mjs's
// and deal.mjs's; nothing here moves a card. Only opacity, transform and a
// small blur are animated. Reduced motion keeps short fades and drops the
// movement, the count and the stamp.

import {canAnimate} from './card_motion.mjs'

export const PHASE = {
  leave: 200, // a part going
  enter: 380, // a part arriving
  overlap: 120, // the arriving part starts this long after the leaving one
  sweep: 300, // or this long, when the trick's cards are going to its winner
  sheet: 520, // the score sheet arriving
  count: 640, // the totals counting up
  stamp: 460, // the hand's points stamped
  roll: 280, // a top bar figure changing
  still: 160, // any fade, with reduced motion
}

const ARRIVE = 'cubic-bezier(.16, 1, .3, 1)'
const LEAVE = 'cubic-bezier(.25, 0, .5, 1)'
const STAMP = 'cubic-bezier(.34, 1.56, .64, 1)'

// The parts of the table that come and go with the phase. Each has an id,
// so a patch keeps or drops the element itself rather than reusing it.
export const BLOCKS = ['phase-heading', 'seat-row', 'bidding-panel', 'table', 'player-hand', 'scoring-panel']

// Parts that hold cards card_motion.mjs moves: they fade without moving, so
// a card flying to its place in them lands where it was measured.
const STILL_BLOCKS = new Set(['table', 'player-hand'])

// Parts that hide (screen readers keep them) rather than leave the page.
const HIDES = new Set(['phase-heading'])

const visible = r => r.w > 2 && r.h > 2

// A part fading in starts all but invisible, not at 0: it can already be
// tapped, and at 0 the browser's tools (and the UI checks) take it for
// hidden.
const FAINT = 0.01

// Which parts came and which went, from the boxes before and after a patch.
// `before` and `after` map a block id to {shown}.
export function planPhase(before, after) {
  const leaving = [], entering = []
  for (const id of BLOCKS) {
    const was = before.get(id), is = after.get(id)
    if (was?.shown && !is?.shown) leaving.push(id)
    else if (is?.shown && !was?.shown) entering.push(id)
  }
  return {leaving, entering}
}

// The keyframes for a part arriving.
export function enterFrames(id, reduced) {
  if (reduced || STILL_BLOCKS.has(id)) return [{opacity: FAINT}, {opacity: 1}]
  if (id === 'scoring-panel') {
    return [
      {opacity: FAINT, transform: 'translateY(14px) scale(.97)', filter: 'blur(3px)'},
      {opacity: 1, transform: 'none', filter: 'blur(0)'},
    ]
  }
  return [{opacity: FAINT, transform: 'translateY(8px)'}, {opacity: 1, transform: 'none'}]
}

// "35" from "35", "−20" from "−20"; anything else is not a number.
export function figure(text) {
  const n = parseInt(String(text).trim().replace('−', '-'), 10)
  return Number.isFinite(n) ? n : null
}

// The numbers a total passes through on its way from `from` to `to`, in
// fives as the game scores, ending on `to`.
export function countSteps(from, to) {
  if (from === null || to === null || from === to) return []
  const step = to > from ? 5 : -5
  const steps = []
  for (let n = from + step; step > 0 ? n < to : n > to; n += step) steps.push(n)
  steps.push(to)
  return steps
}

const show = n => (n < 0 ? `−${-n}` : String(n))

// ---- Reading the page -------------------------------------------------------

function box(el) {
  const r = el.getBoundingClientRect()
  return {x: r.left, y: r.top, w: r.width, h: r.height}
}

// What a stand-in copies from a box the part was in. Read before the
// patch: the patch changes the classes of the boxes that stay.
const kept = name => name === 'class' || name === 'style' || (name.startsWith('data-') && !name.startsWith('data-phx'))

// Each block, its box and the chain of boxes it sits in up to <body>.
function readBlocks(doc) {
  const blocks = new Map()
  const boxes = new Map()
  const boxOf = el => {
    if (!boxes.has(el)) {
      const attrs = [...el.attributes].filter(a => kept(a.name)).map(a => [a.name, a.value])
      boxes.set(el, {...box(el), cl: el.clientLeft, ct: el.clientTop, attrs})
    }
    return boxes.get(el)
  }
  for (const id of BLOCKS) {
    const el = doc.getElementById(id)
    if (!el || el.closest('.phase-ghosts')) continue
    const rect = boxOf(el)
    const shown = visible(rect)
    const chain = []
    for (let a = el.parentElement; a && a !== doc.body; a = a.parentElement) chain.push({el: a, ...boxOf(a)})
    // The heading stays in the page when it hides, changed: it is copied
    // as it is now, in case it goes. It is a line of text.
    const copy = shown && HIDES.has(id) ? el.cloneNode(true) : null
    blocks.set(id, {el, rect, chain, shown, copy})
  }
  return blocks
}

function figures(doc) {
  return [...doc.querySelectorAll('#game-score .score-side strong')]
}

// ---- The copies of parts that left -----------------------------------------

// What a copy must not keep: anything another script or a test looks things
// up by, and anything LiveView would take as its own.
function scrub(node) {
  for (const el of [node, ...node.querySelectorAll('*')]) {
    for (const attr of [...el.attributes]) {
      const name = attr.name
      if (name === 'id' || name === 'name' || name === 'for' || name.startsWith('phx-') ||
          name.startsWith('data-phx') || name === 'data-card' || name === 'aria-live' || name === 'role') {
        el.removeAttribute(name)
      }
    }
  }
}

const place = (el, r, origin) => Object.assign(el.style, {
  position: 'absolute', boxSizing: 'border-box', margin: '0', inset: 'auto',
  left: `${r.x - origin.x}px`, top: `${r.y - origin.y}px`, width: `${r.w}px`, height: `${r.h}px`,
  minWidth: '0', minHeight: '0', maxWidth: 'none', maxHeight: 'none', transform: 'none',
})

// An empty stand-in for a box the part was in: the same tag, classes, data
// and inline style, so the stylesheet treats what is inside it the same,
// but nothing of its own shows.
function standIn(doc, a) {
  const el = doc.createElement(a.el.tagName)
  for (const [name, value] of a.attrs) el.setAttribute(name, value)
  Object.assign(el.style, {
    background: 'transparent', borderColor: 'transparent', boxShadow: 'none', outline: 'none',
    overflow: 'visible', animation: 'none', transition: 'none', pointerEvents: 'none',
  })
  return el
}

// ---- The hook ---------------------------------------------------------------

let active = null

export const phasePatches = {
  onPatchStart(container) { active?.patchStart(container) },
  onPatchEnd(container) { active?.patchEnd(container) },
}

// On an empty element in #game-container (which has its own hook).
export const PhaseMotion = {
  mounted() {
    this.game = this.el.closest('#game-container') || this.el
    this.reduced = window.matchMedia?.('(prefers-reduced-motion: reduce)')
    this.quiet = false
    this.ghosts = new Set()
    active = this
  },
  disconnected() { this.quiet = true },
  reconnected() { this.quiet = false },
  destroyed() {
    if (active === this) active = null
    this.clear()
  },

  live() {
    return canAnimate({
      supported: typeof this.el.animate === 'function',
      connected: !!this.el.closest('.phx-connected'),
      reduced: false, // reduced motion still fades
      hidden: document.visibilityState === 'hidden',
      quiet: this.quiet,
      dialog: !!document.querySelector('dialog[open]'),
    })
  },

  patchStart(container) {
    this.before = null
    if (!container?.contains || !(container.contains(this.game) || this.game.contains(container))) return
    if (!this.live()) return
    this.before = {blocks: readBlocks(document), figures: figures(document).map(el => el.textContent.trim())}
  },

  patchEnd() {
    const before = this.before
    this.before = null
    if (!before || !this.game.isConnected) return
    const reduced = !!this.reduced?.matches
    const after = readBlocks(document)
    const {leaving, entering} = planPhase(before.blocks, after)
    for (const id of leaving) this.leave(before.blocks.get(id), reduced)
    // The last trick's cards go to the winner before the sheet comes.
    const delay = leaving.includes('table') ? PHASE.sweep : leaving.length ? PHASE.overlap : 0
    for (const id of entering) this.enter(after.get(id).el, id, delay, reduced)
    if (entering.includes('scoring-panel') && !reduced) this.score(after.get('scoring-panel').el, delay)
    if (!reduced) this.roll(before.figures)
  },

  enter(el, id, delay, reduced) {
    const duration = reduced ? PHASE.still : id === 'scoring-panel' ? PHASE.sheet : PHASE.enter
    el.animate(enterFrames(id, reduced), {duration, delay, easing: ARRIVE, fill: 'backwards'})
  },

  leave(block, reduced) {
    const doc = document
    const layer = doc.createElement('div')
    layer.className = 'phase-ghosts'
    layer.setAttribute('aria-hidden', 'true')
    layer.inert = true
    let parent = layer
    let origin = {x: 0, y: 0}
    for (const a of [...block.chain].reverse()) {
      const el = standIn(doc, a)
      place(el, a, origin)
      parent.appendChild(el)
      parent = el
      origin = {x: a.x + a.cl, y: a.y + a.ct}
    }
    const copy = block.copy || block.el.cloneNode(true)
    scrub(copy)
    // The trick's cards go to the winner on their own (card_motion.mjs).
    for (const img of copy.querySelectorAll('.trick-slot img')) img.style.visibility = 'hidden'
    place(copy, block.rect, origin)
    copy.style.pointerEvents = 'none'
    parent.appendChild(copy)
    doc.body.appendChild(layer)
    const frames = reduced
      ? [{opacity: 1}, {opacity: 0}]
      : [{opacity: 1, filter: 'blur(0)'}, {opacity: 0, transform: 'scale(.985)', filter: 'blur(2px)'}]
    const animation = copy.animate(frames, {duration: reduced ? PHASE.still : PHASE.leave, easing: LEAVE, fill: 'forwards'})
    const ghost = {layer, animation}
    this.ghosts.add(ghost)
    const done = () => { layer.remove(); this.ghosts.delete(ghost) }
    animation.finished.then(done, done)
  },

  // The sheet's top row is the hand just scored: its totals count up from
  // the row under it and its points are stamped on once they have.
  score(panel, delay) {
    const rows = panel.querySelectorAll('.score-history tbody tr')
    if (rows.length === 0) return
    const [latest, previous] = rows
    const totals = [...latest.querySelectorAll('.score-total')]
    const priors = previous ? [...previous.querySelectorAll('.score-total')] : []
    const start = delay + PHASE.sheet * 0.45
    totals.forEach((cell, i) => {
      const to = figure(cell.textContent)
      const from = previous ? figure(priors[i]?.textContent) : 0
      const steps = countSteps(from, to)
      if (!steps.length) return
      // The count is drawn over the cell (data-count, in the stylesheet);
      // the cell's own text, which assistive tech reads, is the total.
      cell.dataset.count = show(from)
      const each = PHASE.count / steps.length
      steps.forEach((n, k) => {
        setTimeout(() => {
          if (k === steps.length - 1) delete cell.dataset.count
          else cell.dataset.count = show(n)
        }, start + each * (k + 1))
      })
    })
    for (const cell of latest.querySelectorAll('.score-change')) {
      const points = figure(cell.textContent)
      if (points === null || points === 0) continue
      const set = points < 0
      const frames = [
        {opacity: FAINT, transform: 'scale(1.9) rotate(-10deg)'},
        {opacity: 1, transform: 'scale(.92) rotate(2deg)', offset: 0.55},
        {opacity: 1, transform: 'none'},
      ]
      cell.animate(frames, {duration: PHASE.stamp, delay: start + PHASE.count * 0.6, easing: STAMP, fill: 'backwards'})
      if (set) {
        cell.animate([
          {transform: 'none'}, {transform: 'translateX(-3px) rotate(-3deg)'}, {transform: 'translateX(3px) rotate(3deg)'},
          {transform: 'translateX(-2px) rotate(-2deg)'}, {transform: 'none'},
        ], {duration: 380, delay: start + PHASE.count * 0.6 + PHASE.stamp, easing: 'ease-in-out'})
      }
    }
  },

  // A number in the top bar that changed drops into place.
  roll(before) {
    const now = figures(document)
    if (now.length !== before.length) return
    for (const [i, el] of now.entries()) {
      if (el.textContent.trim() === before[i]) continue
      el.animate([
        {opacity: FAINT, transform: 'translateY(-55%)'},
        {opacity: 1, transform: 'none'},
      ], {duration: PHASE.roll, easing: ARRIVE})
    }
  },

  clear() {
    for (const ghost of this.ghosts) { ghost.animation.cancel(); ghost.layer.remove() }
    this.ghosts.clear()
  },
}
