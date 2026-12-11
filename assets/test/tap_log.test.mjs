import test from "node:test"
import assert from "node:assert/strict"
import {createTapLog} from "../js/tap_log.mjs"

class Element {}

// A card button, as far as logClick looks at it.
function card() {
  const el = Object.assign(Object.create(Element.prototype), {
    tagName: "BUTTON", id: "card-button-5_hearts", className: "card-button",
    dataset: {card: "5_hearts"}, textContent: "", getAttribute: () => null,
  })
  el.closest = () => el
  return el
}

function tap(document, at = {}) {
  const event = new Event("click")
  Object.defineProperty(event, "target", {value: card()})
  Object.assign(event, {clientX: 120.4, clientY: 640.6, ...at})
  document.dispatchEvent(event)
}

const PLAYING = {phase: "Playing", currentTurn: "true", autoPlaying: "false", paused: "false"}

function setup(t, dataset = {}) {
  const document = new EventTarget()
  document.visibilityState = "visible"
  t.mock.method(globalThis, "setInterval", () => 1)
  t.mock.method(globalThis, "clearInterval", () => {})
  const restore = []
  const globals = {
    document, Element,
    window: {innerWidth: 390, innerHeight: 844},
    navigator: {userAgent: "iPhone"},
  }
  for (const [key, value] of Object.entries(globals)) {
    const descriptor = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {value, configurable: true})
    restore.push(() => descriptor ? Object.defineProperty(globalThis, key, descriptor) : delete globalThis[key])
  }
  const sent = []
  const base = createTapLog()
  const page = (data = {}) => ({
    ...base,
    el: {dataset: {taps: "true", ...PLAYING, ...dataset, ...data}},
    pushEvent: (event, payload) => sent.push({event, ...payload}),
  })
  const hook = page()
  t.after(() => {
    hook.destroyed()
    restore.forEach(reset => reset())
  })
  return {hook, page, sent, document}
}

test("nothing is sent until somebody taps", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  hook.flush()
  assert.equal(sent.length, 0)

  tap(document)
  hook.flush()
  hook.flush()
  assert.equal(sent.length, 1)
  assert.equal(sent[0].event, "taps")
  assert.equal(sent[0].taps.length, 1)
})

test("a batch says what was tapped, where, and on what screen", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  tap(document)
  hook.flush()
  const [batch] = sent
  assert.equal(batch.device, "mobile")
  assert.equal(batch.w, 390)
  assert.equal(batch.h, 844)
  assert.equal(typeof batch.now, "number")
  const [click] = batch.taps
  assert.equal(click.el, "button#card-button-5_hearts.card-button")
  assert.equal(click.card, "5_hearts")
  assert.equal(click.phase, "Playing")
  assert.equal(click.turn, true)
  assert.equal(click.dead, false)
  assert.equal(click.x, 120)
  assert.equal(click.y, 641)
  assert.equal(typeof click.ts, "number")
})

test("a card tapped while the game is paused is a dead click, and says so", t => {
  const {hook, document} = setup(t, {paused: "true"})
  hook.mounted()
  tap(document)
  const [click] = hook.taps
  assert.equal(click.dead, true)
  assert.equal(click.paused, true)
})

test("a card tapped outside the keep and the play is a dead click", t => {
  const {hook, document} = setup(t, {phase: "Bidding"})
  hook.mounted()
  tap(document)
  assert.equal(hook.taps[0].dead, true)
})

test("taps on a table that lost its server are kept and sent when it is back", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  hook.disconnected()
  tap(document)
  tap(document)
  hook.flush()
  assert.equal(sent.length, 0)

  hook.reconnected()
  assert.equal(sent.length, 1)
  assert.equal(sent[0].taps.length, 2)
})

test("a table that stays cut off holds no more than its limit", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  hook.disconnected()
  for (let i = 0; i < hook.MAX_TAPS + 50; i++) tap(document)
  assert.equal(hook.taps.length, hook.MAX_TAPS)
  assert.equal(sent.length, 0)
})

test("a full batch goes at once", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  for (let i = 0; i < hook.MAX_TAPS + 1; i++) tap(document)
  assert.equal(sent.length, 1)
  assert.equal(sent[0].taps.length, hook.MAX_TAPS)
  assert.equal(hook.taps.length, 1)
})

test("a page going to the background sends what it has", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  tap(document)
  document.visibilityState = "hidden"
  document.dispatchEvent(new Event("visibilitychange"))
  assert.equal(sent.length, 1)
})

test("leaving the table sends the last taps once", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  tap(document)
  hook.destroyed()
  hook.destroyed()
  assert.equal(sent.length, 1)
  tap(document)
  assert.equal(sent.length, 1)
})

test("the server switching the log off drops what is held and stops listening", t => {
  const {hook, sent, document} = setup(t)
  hook.mounted()
  tap(document)
  hook.el.dataset.taps = "false"
  hook.updated()
  tap(document)
  hook.flush()
  hook.reconnected()
  hook.destroyed()
  assert.equal(sent.length, 0)
})

test("a table the server does not log never listens", t => {
  const {hook, sent, document} = setup(t, {taps: "false"})
  hook.mounted()
  tap(document)
  hook.destroyed()
  assert.equal(sent.length, 0)
  assert.equal(hook.taps, undefined)
})

test("the next table takes over from the old one, and each tap is logged once", t => {
  const {page, sent, document} = setup(t)
  const old = page()
  const next = page()

  old.mounted()
  tap(document)
  next.mounted()
  assert.equal(sent.length, 1)
  assert.equal(sent[0].taps.length, 1)

  tap(document)
  old.destroyed()
  assert.equal(next.taps.length, 1)
  next.destroyed()
  assert.equal(sent.length, 2)
  assert.equal(sent[1].taps.length, 1)
})
