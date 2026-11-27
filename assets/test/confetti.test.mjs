import test from 'node:test'
import assert from 'node:assert/strict'
import {BURSTS, COLORS, Celebrate, burst, celebration, makeParticles, sizing, step} from '../js/confetti.mjs'

// A seeded generator, so particle sets are repeatable.
function seeded(seed = 7) {
  return () => {
    seed = (seed * 16807) % 2147483647
    return (seed - 1) / 2147483646
  }
}

// A window and document with a canvas, driven one animation frame at a time.
function page({width = 390, height = 844, still = false} = {}) {
  const frames = new Map()
  let nextFrame = 1
  const listeners = new Map()
  const calls = []
  const ctx = new Proxy({}, {
    get(target, name) {
      if (name in target) return target[name]
      return (...args) => { calls.push(name) }
    },
    set(target, name, value) { target[name] = value; return true },
  })
  const body = {children: [], appendChild(node) { this.children.push(node); node.parent = this }}
  const doc = {
    body,
    createElement() {
      return {style: {}, attrs: {}, setAttribute(k, v) { this.attrs[k] = v },
        getContext: () => ctx,
        remove() { body.children.splice(body.children.indexOf(this), 1); this.parent = null }}
    },
    querySelector: () => null,
  }
  const win = {
    innerWidth: width, innerHeight: height, devicePixelRatio: 3,
    requestAnimationFrame(fn) { frames.set(nextFrame, fn); return nextFrame++ },
    cancelAnimationFrame(id) { frames.delete(id) },
    addEventListener(name, fn) { listeners.set(name, fn) },
    removeEventListener(name) { listeners.delete(name) },
    matchMedia: () => ({matches: still}),
  }
  doc.defaultView = win
  let now = 1000
  return {doc, win, body, frames, listeners, calls,
    // Runs every pending frame `ms` milliseconds after the last.
    advance(ms) {
      now += ms
      const pending = [...frames.entries()]
      frames.clear()
      pending.forEach(([, fn]) => fn(now))
    },
    run(ms, every = 16) { for (let t = 0; t < ms; t += every) this.advance(every) },
  }
}

test('a game burst is bigger and longer than a hand', () => {
  assert.ok(BURSTS.hand.duration >= 1200 && BURSTS.hand.duration <= 1600)
  assert.ok(BURSTS.game.duration >= 2800 && BURSTS.game.duration <= 3200)
  assert.ok(BURSTS.game.count > BURSTS.hand.count * 2)
  assert.ok(BURSTS.hand.count <= 80, 'a hand stays restrained')
  assert.equal(sizing('hand', 390).count, BURSTS.hand.count)
  assert.ok(sizing('hand', 1400).count <= 100, 'even on a wide screen')
  assert.ok(sizing('game', 1400).grow > 1)
})

test('a hand fans up from its origin in the site colours', () => {
  const particles = makeParticles('hand', 390, 844, {x: 120, y: 90}, seeded())
  assert.equal(particles.length, BURSTS.hand.count)
  for (const p of particles) {
    assert.deepEqual([p.x, p.y], [120, 90])
    assert.ok(p.vy < 0, 'every piece starts upward')
    assert.ok(COLORS.includes(p.color) || p.shape !== 'paper')
  }
  assert.ok(particles.some(p => p.shape !== 'paper'), 'some pieces are card pips')
  assert.deepEqual(makeParticles('hand', 390, 844, {x: 120, y: 90}, seeded()), particles)
})

test('a game throws from both bottom corners toward the middle', () => {
  const particles = makeParticles('game', 1400, 900, null, seeded())
  const left = particles.filter(p => p.x < 0), right = particles.filter(p => p.x > 1400)
  assert.equal(left.length + right.length, sizing('game', 1400).count)
  assert.ok(left.every(p => p.vx > 0 && p.vy < 0 && p.y > 900))
  assert.ok(right.every(p => p.vx < 0 && p.vy < 0))
  assert.ok(particles.some(p => p.delay > 0.3), 'a second throw follows the first')
})

test('pieces rise, slow, fall and leave the window', () => {
  const spec = BURSTS.hand
  const p = {x: 0, y: 100, vx: 300, vy: -500, rot: 0, spin: 1, flip: 0, flipRate: 1, sway: 0, swayRate: 1}
  step(p, 1 / 60, spec, 844)
  assert.ok(p.y < 100 && p.vx < 300)
  let alive = true, frames = 0
  while (alive && frames < 600) { alive = step(p, 1 / 60, spec, 844); frames++ }
  assert.equal(alive, false)
  assert.ok(frames < 300, `left the window after ${frames} frames`)
})

test('a burst draws on one inert canvas and removes it when done', () => {
  const pg = page()
  burst('hand', {doc: pg.doc, win: pg.win, rand: seeded()})
  const [canvas] = pg.body.children
  assert.equal(canvas.attrs['aria-hidden'], 'true')
  assert.equal(canvas.style.pointerEvents, 'none')
  assert.equal(canvas.style.position, 'fixed')
  assert.equal(canvas.width, 390 * 2, 'device pixels are capped at 2x')
  pg.run(400)
  assert.ok(pg.calls.includes('fillRect') && pg.calls.includes('fill'))
  pg.run(BURSTS.hand.duration)
  assert.equal(pg.body.children.length, 0)
  assert.equal(pg.frames.size, 0)
  assert.equal(pg.listeners.size, 0)
})

test('stop() ends a burst mid-flight with nothing left behind', () => {
  const pg = page({width: 1400, height: 900})
  const b = burst('game', {doc: pg.doc, win: pg.win, rand: seeded()})
  pg.run(500)
  b.stop(); b.stop()
  assert.equal(pg.body.children.length, 0)
  assert.equal(pg.frames.size, 0)
  assert.equal(pg.listeners.size, 0)
})

test('a burst does not resume after the tab was hidden past its end', () => {
  const pg = page()
  burst('hand', {doc: pg.doc, win: pg.win, rand: seeded()})
  pg.advance(16)
  pg.advance(60_000)
  assert.equal(pg.body.children.length, 0)
})

test('celebrate once per hand, only for a win the server saw, never with reduced motion', () => {
  assert.equal(celebration({}, null, false), null)
  assert.equal(celebration({celebrate: 'bogus'}, null, false), null)
  const first = celebration({celebrate: 'hand', hand: '3'}, null, false)
  assert.deepEqual(first, {kind: 'hand', key: 'hand:3', play: true})
  assert.equal(celebration({celebrate: 'hand', hand: '3'}, first.key, false), null)
  assert.equal(celebration({celebrate: 'game', hand: '9'}, first.key, false).kind, 'game')
  assert.equal(celebration({celebrate: 'hand', hand: '4'}, null, true).play, false)
})

test('the hook bursts on mount, not again on patches, and stops when destroyed', () => {
  const pg = page()
  const el = {dataset: {celebrate: 'hand', hand: '2'}, ownerDocument: pg.doc}
  const hook = {...Celebrate, el}
  hook.mounted()
  assert.equal(pg.body.children.length, 1)
  hook.updated(); hook.updated()
  assert.equal(pg.body.children.length, 1)
  hook.destroyed()
  assert.equal(pg.body.children.length, 0)
})

test('the hook ignores a panel with nothing to celebrate, and reduced motion', () => {
  const pg = page()
  const hook = {...Celebrate, el: {dataset: {hand: '2'}, ownerDocument: pg.doc}}
  hook.mounted(); hook.updated()
  assert.equal(pg.body.children.length, 0)
  const still = page({still: true})
  const quiet = {...Celebrate, el: {dataset: {celebrate: 'game', hand: '9'}, ownerDocument: still.doc}}
  quiet.mounted()
  assert.equal(still.body.children.length, 0)
})
