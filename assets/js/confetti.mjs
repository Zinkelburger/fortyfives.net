// A small celebration when your team wins a hand, and a bigger one when it
// wins the game: paper and card pips in the table's own colours, thrown on
// one full-window canvas that takes no clicks, hides from assistive tech
// and is removed when the burst is over.

// Accent blue, trick-winner gold, the logo's red and the table's light ink.
// Red pips take the lighter red the table shows red suits in.
export const COLORS = ['#81cbf8', '#f5c451', '#d40422', '#f0f7fc']
const PIP_COLORS = {heart: '#ff8a9a', diamond: '#ff8a9a', spade: '#f0f7fc', club: '#f0f7fc'}
const PIPS = ['heart', 'diamond', 'spade', 'club']

// A hand is a short pop from the line that gives the score; a game is two
// throws from the bottom corners that drift down for a few seconds.
export const BURSTS = {
  hand: {count: 72, duration: 1400, pips: 0.18, gravity: 1300, drag: 2.4, fade: 0.35},
  game: {count: 150, duration: 3000, pips: 0.22, gravity: 520, drag: 2.3, fade: 0.25},
}

const MAX_STEP = 1 / 30

// A random number in [lo, hi).
const between = (rand, lo, hi) => lo + rand() * (hi - lo)

function particle(rand, spec, grow, x, y, vx, vy, delay) {
  const pip = rand() < spec.pips
  const shape = pip ? PIPS[Math.floor(rand() * PIPS.length)] : 'paper'
  const size = (pip ? between(rand, 10, 14) : between(rand, 6, 10)) * grow
  return {
    x, y, vx, vy, delay, shape,
    w: size,
    h: pip ? size : size * between(rand, 0.45, 0.7),
    color: pip ? PIP_COLORS[shape] : COLORS[Math.floor(rand() * COLORS.length)],
    rot: between(rand, 0, Math.PI * 2),
    spin: between(rand, -9, 9),
    flip: between(rand, 0, Math.PI * 2),
    flipRate: between(rand, 6, 14),
    sway: between(rand, 20, 70),
    swayRate: between(rand, 3, 7),
  }
}

// How many pieces, and how much bigger, for a window this wide: a computer
// screen gets a few more, slightly larger pieces than a phone.
export function sizing(kind, width) {
  const wide = width >= 900
  return {count: Math.round(BURSTS[kind].count * (wide ? 1.3 : 1)), grow: wide ? 1.2 : 1}
}

// The particles of a burst in a `width` x `height` window. A hand fans
// upward and out from `origin`; a game throws from both bottom corners.
export function makeParticles(kind, width, height, origin, rand = Math.random) {
  const spec = BURSTS[kind]
  const {count, grow} = sizing(kind, width)
  const out = []
  if (kind === 'game') {
    // Speeds in proportion to the window, so every throw tops out between
    // about half and four fifths of the way up, and reaches a quarter to
    // half of the way across, whatever the screen.
    for (let i = 0; i < count; i++) {
      const left = i % 2 === 0
      const vx = width * spec.drag * between(rand, 0.22, 0.5) * (left ? 1 : -1)
      const vy = -height * 2.6 * between(rand, 0.62, 1)
      const delay = i < count * 0.6 ? between(rand, 0, 0.12) : between(rand, 0.35, 0.55)
      out.push(particle(rand, spec, grow, left ? -8 : width + 8, height + 8, vx, vy, delay))
    }
  } else {
    const scale = Math.min(1.25, Math.max(0.7, width / 600))
    for (let i = 0; i < count; i++) {
      const angle = between(rand, -Math.PI * 0.94, -Math.PI * 0.06)
      const speed = between(rand, 260, 700) * scale
      out.push(particle(rand, spec, grow, origin.x, origin.y, Math.cos(angle) * speed,
        Math.sin(angle) * speed, between(rand, 0, 0.05)))
    }
  }
  return out
}

// Advances one particle by `dt` seconds of air resistance, gravity and
// flutter. Returns false once it is out of the window for good.
export function step(p, dt, spec, height) {
  const slow = Math.exp(-spec.drag * dt)
  p.vx *= slow
  p.vy = p.vy * slow + spec.gravity * dt
  p.x += p.vx * dt
  p.y += p.vy * dt
  p.rot += p.spin * dt
  p.flip += p.flipRate * dt
  p.swayAt = (p.swayAt || 0) + dt
  p.x += Math.sin(p.swayAt * p.swayRate) * p.sway * dt
  return !(p.vy > 0 && p.y > height + 30)
}

// Each shape drawn in a unit box centred on the origin.
const SHAPES = {
  heart(ctx) {
    ctx.moveTo(0, 0.45)
    ctx.bezierCurveTo(-0.6, 0.02, -0.48, -0.5, 0, -0.18)
    ctx.bezierCurveTo(0.48, -0.5, 0.6, 0.02, 0, 0.45)
  },
  diamond(ctx) {
    ctx.moveTo(0, -0.5); ctx.lineTo(0.36, 0); ctx.lineTo(0, 0.5); ctx.lineTo(-0.36, 0)
  },
  spade(ctx) {
    ctx.moveTo(0, -0.5)
    ctx.bezierCurveTo(0.6, -0.04, 0.46, 0.4, 0, 0.16)
    ctx.bezierCurveTo(-0.46, 0.4, -0.6, -0.04, 0, -0.5)
    ctx.moveTo(0, 0.05); ctx.lineTo(0.15, 0.5); ctx.lineTo(-0.15, 0.5)
  },
  club(ctx) {
    for (const [x, y] of [[0, -0.24], [-0.24, 0.08], [0.24, 0.08]]) {
      ctx.moveTo(x + 0.22, y)
      ctx.arc(x, y, 0.22, 0, Math.PI * 2)
    }
    ctx.moveTo(0, 0); ctx.lineTo(0.13, 0.5); ctx.lineTo(-0.13, 0.5)
  },
}

function draw(ctx, p, dpr) {
  const cos = Math.cos(p.rot), sin = Math.sin(p.rot)
  // Paper tumbles end over end; pips only rock, so they stay recognisable.
  const tumble = p.shape === 'paper' ? Math.cos(p.flip) : 0.75 + 0.25 * Math.cos(p.flip)
  const sx = p.w * dpr, sy = p.h * dpr * tumble
  ctx.fillStyle = p.color
  if (p.shape === 'paper') {
    ctx.setTransform(cos * dpr, sin * dpr, -sin * dpr * tumble, cos * dpr * tumble, p.x * dpr, p.y * dpr)
    ctx.fillRect(-p.w / 2, -p.h / 2, p.w, p.h)
  } else {
    ctx.setTransform(cos * sx, sin * sx, -sin * sy, cos * sy, p.x * dpr, p.y * dpr)
    ctx.beginPath()
    SHAPES[p.shape](ctx)
    ctx.closePath()
    ctx.fill()
  }
}

// Throws one burst and returns {stop}. It ends by itself after the burst's
// duration of wall time, so a tab hidden mid-burst does not resume an old
// one; stop() ends it at once. Either way the canvas is gone afterwards.
export function burst(kind, {doc = document, win = window, origin, rand = Math.random} = {}) {
  const spec = BURSTS[kind]
  if (!spec || !doc.body) return {stop() {}}
  const canvas = doc.createElement('canvas')
  canvas.className = 'confetti-canvas'
  canvas.setAttribute('aria-hidden', 'true')
  Object.assign(canvas.style, {position: 'fixed', inset: '0', width: '100%', height: '100%',
    pointerEvents: 'none', zIndex: '900'})
  const ctx = canvas.getContext('2d')
  if (!ctx) return {stop() {}}
  doc.body.appendChild(canvas)

  let width = 0, height = 0, dpr = 1
  const fit = () => {
    width = win.innerWidth
    height = win.innerHeight
    dpr = Math.min(win.devicePixelRatio || 1, 2)
    canvas.width = Math.round(width * dpr)
    canvas.height = Math.round(height * dpr)
  }
  fit()
  win.addEventListener('resize', fit)

  const from = origin || {x: width / 2, y: height * 0.15}
  let live = makeParticles(kind, width, height, from, rand)
  const total = spec.duration
  let started = null, last = null, frame = null, stopped = false

  const stop = () => {
    if (stopped) return
    stopped = true
    if (frame !== null) win.cancelAnimationFrame(frame)
    win.removeEventListener('resize', fit)
    canvas.remove()
  }

  const tick = now => {
    frame = null
    if (stopped) return
    if (started === null) started = last = now
    const elapsed = now - started
    if (elapsed >= total) return stop()
    const dt = Math.min((now - last) / 1000, MAX_STEP)
    last = now
    const seconds = elapsed / 1000
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    ctx.globalAlpha = Math.min(1, (total - elapsed) / (total * spec.fade))
    live = live.filter(p => {
      if (p.delay > seconds) return true
      if (!step(p, dt, spec, height)) return false
      draw(ctx, p, dpr)
      return true
    })
    if (live.length === 0) return stop()
    frame = win.requestAnimationFrame(tick)
  }
  frame = win.requestAnimationFrame(tick)
  return {stop}
}

// What the scoring panel asks for: "hand" or "game" when the server saw
// this hand end with a win for the viewer's team (data-celebrate), once per
// hand (data-hand), and never with reduced motion.
export function celebration(dataset, done, still) {
  const kind = dataset.celebrate
  if (kind !== 'hand' && kind !== 'game') return null
  const key = `${kind}:${dataset.hand || ''}`
  if (key === done) return null
  return {kind, key, play: !still}
}

// On the live table's scoring panel (#scoring-panel), never the Scores dialog.
export const Celebrate = {
  mounted() {
    this.done = null
    this.check()
  },
  updated() { this.check() },
  destroyed() { this.current?.stop() },
  check() {
    const win = this.el.ownerDocument.defaultView
    const still = win.matchMedia?.('(prefers-reduced-motion: reduce)').matches
    const next = celebration(this.el.dataset, this.done, still)
    if (!next) return
    this.done = next.key
    if (!next.play) return
    this.current?.stop()
    this.current = burst(next.kind, {doc: this.el.ownerDocument, win, origin: this.origin()})
  },
  // The hand's pop starts at the height of the line that says how it went,
  // from the middle of the window.
  origin() {
    const doc = this.el.ownerDocument
    const line = doc.querySelector('.game-live .turn-text')
    if (!line || !doc.createRange) return undefined
    const range = doc.createRange()
    range.selectNodeContents(line)
    const box = range.getBoundingClientRect()
    if (!box || box.width === 0) return undefined
    const view = doc.defaultView
    const x = view && view.innerWidth ? view.innerWidth / 2 : box.left + box.width / 2
    return {x, y: box.top + box.height / 2}
  },
}
