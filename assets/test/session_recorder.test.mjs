import test from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {createSessionRecorder, UNRECORDED} from "../js/session_recorder.mjs"

function setup(t, enabled = true) {
  const document = new EventTarget()
  document.visibilityState = "visible"
  t.mock.method(globalThis, "setInterval", () => 1)
  t.mock.method(globalThis, "clearInterval", () => {})
  const restore = []
  const globals = {document, window: {innerWidth: 390, innerHeight: 844}, navigator: {userAgent: "iPhone"}}
  for (const [key, value] of Object.entries(globals)) {
    const descriptor = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {value, configurable: true})
    restore.push(() => descriptor ? Object.defineProperty(globalThis, key, descriptor) : delete globalThis[key])
  }
  const starts = []
  const sent = []
  const record = (options) => {
    const session = {options, stopped: false}
    starts.push(session)
    options.emit({type: 4, timestamp: Date.now(), data: {width: 390, height: 844}})
    options.emit({type: 2, timestamp: Date.now(), data: {node: {id: starts.length}}})
    return () => { session.stopped = true }
  }
  const hook = {
    ...createSessionRecorder(() => record),
    el: {dataset: {record: String(enabled)}},
    pushEvent: (event, payload) => sent.push({event, ...payload}),
  }
  t.after(() => {
    hook.destroyed()
    restore.forEach(reset => reset())
  })
  return {hook, starts, sent, document}
}

test("reconnect opens a fresh stream with a full snapshot and device metadata", t => {
  const {hook, starts, sent} = setup(t)
  hook.mounted()
  assert.equal(sent[0].seq, 0)
  starts[0].options.emit({type: 3, timestamp: Date.now(), data: {source: 0}})
  hook.flush()
  assert.equal(sent[1].seq, 1)
  starts[0].options.emit({type: 3, timestamp: Date.now(), data: {source: 1}})
  hook.disconnected()
  assert.equal(starts[0].stopped, true)
  hook.flush()
  assert.equal(sent.length, 2)

  hook.reconnected()
  assert.equal(starts.length, 2)
  assert.equal(sent[2].seq, 0)
  assert.equal(sent[2].device, "mobile")
  assert.equal(sent[2].w, 390)
  assert.equal(sent[2].h, 844)
  assert.deepEqual(JSON.parse(sent[2].data).map(e => e.type), [4, 2])
  assert.equal(JSON.parse(sent[2].data)[1].data.node.id, 2)
  hook.reconnected()
  assert.equal(starts.length, 2)
})

test("disconnect drops pending clicks and removes the visibility handler", t => {
  const {hook, starts, sent, document} = setup(t)
  hook.mounted()
  starts[0].options.emit({type: 3, timestamp: Date.now()})
  hook.clicks.push({ts: Date.now(), dead: true})
  hook.disconnected()
  document.visibilityState = "hidden"
  document.dispatchEvent(new Event("visibilitychange"))
  assert.equal(sent.length, 1)
  hook.reconnected()
  assert.deepEqual(sent[1].clicks, [])
})

test("server recording limits stop capture and do not flush rejected data", t => {
  const {hook, starts, sent} = setup(t)
  hook.mounted()
  starts[0].options.emit({type: 3, timestamp: Date.now()})
  hook.el.dataset.record = "false"
  hook.updated()
  hook.disconnected()
  hook.reconnected()
  hook.destroyed()
  assert.equal(starts[0].stopped, true)
  assert.equal(starts.length, 1)
  assert.equal(sent.length, 1)
})

test("disabled recording stays off; navigation flushes an enabled recording once", t => {
  const {hook, starts, sent} = setup(t, false)
  hook.mounted()
  assert.equal(starts.length, 0)
  hook.el.dataset.record = "true"
  hook.reconnected()
  starts[0].options.emit({type: 3, timestamp: Date.now()})
  hook.destroyed()
  hook.destroyed()
  assert.equal(sent.length, 2)
  assert.equal(sent[1].seq, 1)
})

// A tap on a card button, as far as logClick looks at it.
function logged(t, dataset) {
  class Element {}
  const descriptor = Object.getOwnPropertyDescriptor(globalThis, "Element")
  Object.defineProperty(globalThis, "Element", {value: Element, configurable: true})
  t.after(() => descriptor ? Object.defineProperty(globalThis, "Element", descriptor) : delete globalThis.Element)
  const record = () => () => {}
  record.addCustomEvent = () => {}
  const hook = {...createSessionRecorder(() => record), el: {dataset}, clicks: []}
  const card = Object.assign(Object.create(Element.prototype), {
    tagName: "BUTTON", id: "card-button-5_hearts", className: "card-button",
    dataset: {card: "5_hearts"}, textContent: "", getAttribute: () => null,
  })
  card.closest = () => card
  hook.logClick({target: card})
  return hook.clicks[0]
}

test("a card tapped while the game is paused is a dead click, and says so", t => {
  const click = logged(t, {phase: "Playing", currentTurn: "true", autoPlaying: "false", paused: "true"})
  assert.equal(click.dead, true)
  assert.equal(click.paused, true)
  assert.equal(click.card, "5_hearts")
})

test("the same tap on a running game is live", t => {
  const click = logged(t, {phase: "Playing", currentTurn: "true", autoPlaying: "false", paused: "false"})
  assert.equal(click.dead, false)
  assert.equal(click.paused, false)
})

test("the next table's recording survives the old table's late destroy", t => {
  const {starts, sent} = setup(t, false)
  const record = (options) => {
    const session = {options, stopped: false}
    starts.push(session)
    return () => { session.stopped = true }
  }
  const base = createSessionRecorder(() => record)
  const page = () => ({...base, el: {dataset: {record: "true"}}, pushEvent: (event, payload) => sent.push({event, ...payload})})
  const old = page()
  const next = page()

  old.mounted()
  next.mounted()
  assert.equal(starts.length, 2)
  assert.equal(starts[0].stopped, true)

  old.destroyed()
  assert.equal(starts[1].stopped, false)

  next.destroyed()
  assert.equal(starts[1].stopped, true)
})

// rrweb arrives as its own script: the hook asks for it once and starts
// when it lands, unless the view has gone away by then.
function lazyPage(t, load) {
  const {starts, sent} = setup(t, false)
  const record = (options) => {
    const session = {options, stopped: false}
    starts.push(session)
    options.emit({type: 2, timestamp: Date.now(), data: {}})
    return () => { session.stopped = true }
  }
  let loads = 0
  const base = createSessionRecorder(() => { loads++; return load(record) })
  const page = () => ({...base, el: {dataset: {record: "true"}}, pushEvent: (event, payload) => sent.push({event, ...payload})})
  return {page, starts, sent, loads: () => loads}
}

test("recording starts once the loaded rrweb arrives", async t => {
  const {page, starts, sent, loads} = lazyPage(t, record => Promise.resolve(record))
  const hook = page()
  hook.mounted()
  hook.reconnected()
  assert.equal(starts.length, 0)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(loads(), 1)
  assert.equal(starts.length, 1)
  assert.equal(sent[0].seq, 0)
  hook.destroyed()
  assert.equal(starts[0].stopped, true)
})

test("a table that leaves before rrweb arrives never records", async t => {
  const {page, starts, sent} = lazyPage(t, record => Promise.resolve(record))
  const hook = page()
  hook.mounted()
  hook.destroyed()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(starts.length, 0)
  assert.equal(sent.length, 0)
})

test("a failed load leaves the table unrecorded and retries on reconnect", async t => {
  let fail = true
  const {page, starts, loads} = lazyPage(t, record => fail ? Promise.reject(new Error("offline")) : Promise.resolve(record))
  const hook = page()
  hook.mounted()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(starts.length, 0)
  fail = false
  hook.disconnected()
  hook.reconnected()
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(loads(), 2)
  assert.equal(starts.length, 1)
  hook.destroyed()
})

// The glide and fade copies are named by the modules that make them: a
// renamed layer would be back in every recording without this failing.
test("the copies made for glides and fades are left out of the recording", t => {
  const {hook, starts} = setup(t)
  hook.mounted()
  assert.equal(starts[0].options.blockSelector, UNRECORDED)
  const classes = UNRECORDED.split(",").map(selector => selector.trim().replace(/^\./, ""))
  assert.deepEqual(classes, ["card-motion-layer", "phase-ghosts"])
  const source = file => readFileSync(new URL(`../js/${file}`, import.meta.url), "utf8")
  assert.match(source("card_motion.mjs"), /className = 'card-motion-layer'/)
  assert.match(source("phase_motion.mjs"), /className = 'phase-ghosts'/)
  const css = readFileSync(new URL("../css/app.css", import.meta.url), "utf8")
  for (const name of classes) assert.match(css, new RegExp(`\\.${name} \\{ position: fixed;`))
})
