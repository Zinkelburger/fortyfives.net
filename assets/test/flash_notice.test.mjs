import test from "node:test"
import assert from "node:assert/strict"
import {AutoDismissFlash} from "../js/flash_notice.mjs"

const notice = words => {
  const set = []
  const bar = {
    offsetWidth: 1,
    style: {set animation(value) { set.push(value) }},
    addEventListener(name, run) { this[name] = run },
  }
  const message = {textContent: words}
  const el = {
    clicks: 0,
    click() { this.clicks += 1 },
    querySelector: selector => (selector === ".progress-bar" ? bar : message),
  }
  const hook = Object.assign(Object.create(AutoDismissFlash), {el})
  hook.mounted()
  return {hook, el, bar, message, set}
}

test("the notice closes when its bar has drained", () => {
  const {el, bar} = notice("Table full")
  bar.animationend()
  assert.equal(el.clicks, 1)
})

test("new words start the bar again", () => {
  const {hook, message, set} = notice("Table full")
  message.textContent = "Server full"
  hook.updated()
  assert.deepEqual(set, ["none", ""])
})

test("a patch that leaves the words alone leaves the bar alone", () => {
  const {hook, set} = notice("Table full")
  hook.updated()
  assert.deepEqual(set, [])
})
