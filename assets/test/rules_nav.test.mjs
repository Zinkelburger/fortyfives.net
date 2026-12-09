import test from 'node:test'
import assert from 'node:assert/strict'
import {RulesNav, currentIndex} from '../js/rules_nav.mjs'

test('the section being read is the last whose heading reached the line', () => {
  assert.equal(currentIndex([300, 900, 1500], 24), 0)
  assert.equal(currentIndex([-200, 24, 600], 24), 1)
  assert.equal(currentIndex([-900, -300, 25], 24), 1)
  assert.equal(currentIndex([-900, -300, -10], 24), 2)
})

function fixture(t, {tops, barTop = 0, scrollY = 0, pageHeight = 5000, hash = '', deferred = [], targets = {}, disclosures = [], onLayout = () => {}}) {
  const listeners = {}
  const events = {}
  const section = (id, title, top) => ({
    id, dataset: {rulesSection: title}, getBoundingClientRect: () => ({top}),
  })
  const link = id => {
    const attrs = {}
    return {
      dataset: {section: id}, attrs,
      setAttribute(name, value) { attrs[name] = value },
      removeAttribute(name) { delete attrs[name] },
    }
  }
  const sections = [section('glance', 'At a glance', tops[0]), section('cards', 'Card ranks', tops[1]),
    section('online', 'Playing online', tops[2])]
  const links = ['glance', 'cards', 'online', 'glance', 'cards', 'online'].map(link)
  const bar = {
    offsetHeight: 52,
    getBoundingClientRect: () => ({bottom: barTop + 52}),
  }
  const toggleAttrs = {}
  const toggle = {
    contains: target => target === toggle,
    setAttribute(name, value) { toggleAttrs[name] = value },
    focus() { toggle.focused = true },
  }
  const label = {textContent: 'At a glance'}
  const list = {hidden: true, style: {}}
  const el = {
    dataset: {layout: '2'},
    querySelectorAll: selector => ({
      '[data-rules-section]': sections,
      'a[data-section]': links,
      'details.learn-disclosure:not([open])': disclosures.filter(details => !details.open),
    })[selector],
    querySelector: selector => ({
      '.learn-bar': bar, '.learn-bar-toggle': toggle, '.learn-bar-current': label,
      '.learn-bar-list': list,
    })[selector],
  }
  const target = {
    addEventListener(name, fn) { listeners[name] = fn },
    removeEventListener(name) { delete listeners[name] },
  }
  // Idle callbacks wait until the test runs them; the <head> holds the
  // style that marks parts laid out, and a part is deferred until it does.
  const idles = []
  const head = {style: null, appendChild(node) { head.style = node; node.remove = () => { head.style = null } }}
  let layouts = 0
  Object.defineProperty(el, 'offsetHeight', {get: () => { onLayout(); return ++layouts }})
  const scrolls = []
  globalThis.window = {...target, innerHeight: 800, scrollY, location: {hash},
    scrollBy: options => scrolls.push(options),
    requestIdleCallback: fn => idles.push(fn)}
  globalThis.document = {...target, documentElement: {scrollHeight: pageHeight}, head,
    createElement: () => ({textContent: ''}),
    getElementById: id => head.style && head.style.id === id ? head.style : targets[id] ?? null}
  const shownCss = () => head.style?.textContent ?? ''
  const deferredNow = section => deferred.includes(section.id) &&
    !shownCss().includes(`#${section.id}{`) && !shownCss().includes('#rules section{')
  globalThis.getComputedStyle = section => ({contentVisibility: deferredNow(section) ? 'auto' : 'visible'})
  globalThis.requestAnimationFrame = fn => { fn(); return 1 }
  globalThis.cancelAnimationFrame = () => {}
  t.after(() => { delete globalThis.window; delete globalThis.document; delete globalThis.getComputedStyle })

  const hook = {...RulesNav, el, handleEvent(name, fn) { events[name] = fn }}
  hook.mounted()
  const idle = () => { const fn = idles.shift(); fn && fn() }
  return {hook, links, label, list, toggle, toggleAttrs, listeners, idles, idle, shownCss,
    layouts: () => layouts, head, scrolls, events}
}

test('in the opening the bar names the first section and no link is marked', t => {
  // The first section's top is past 0.4 of the 800 window.
  const {label, links} = fixture(t, {tops: [400, 1200, 3000], barTop: 100})
  assert.equal(label.textContent, 'At a glance')
  assert.deepEqual(links.map(l => l.attrs['aria-current']), Array(6).fill(undefined))
})

test('once the first section has come up the window it is current', t => {
  const {hook, label, links} = fixture(t, {tops: [400, 1200, 3000], barTop: 100})
  hook.sections[0].getBoundingClientRect = () => ({top: 300})
  hook.update()
  assert.equal(label.textContent, 'At a glance')
  assert.deepEqual(links.map(l => l.attrs['aria-current']),
    ['location', undefined, undefined, 'location', undefined, undefined])

  // Back at the top the mark goes again.
  hook.sections[0].getBoundingClientRect = () => ({top: 400})
  hook.update()
  assert.deepEqual(links.map(l => l.attrs['aria-current']), Array(6).fill(undefined))
})

test('further down the bar names the section being read, in every list', t => {
  const {label, links} = fixture(t, {tops: [-900, 60, 2000]})
  // 60 is above the reading line once the bar's own height is counted.
  assert.equal(label.textContent, 'Card ranks')
  assert.deepEqual(links.map(l => l.attrs['aria-current']),
    [undefined, 'location', undefined, undefined, 'location', undefined])
})

test('the open list is as tall as the window under the bar', t => {
  const {list, toggle, listeners} = fixture(t, {tops: [400, 1200, 3000], barTop: 100})
  listeners.click({target: toggle})
  // 800 of window, the bar's foot at 152, and 12 clear under the list.
  assert.equal(list.style.maxHeight, '636px')
})

test('the end of the page is the last section, however short', t => {
  const {label} = fixture(t, {
    tops: [-4000, -3000, 500], scrollY: 4200, pageHeight: 5000,
  })
  assert.equal(label.textContent, 'Playing online')
})

test('a tap on the bar opens its list; a tap elsewhere or Escape closes it', t => {
  const {list, toggle, toggleAttrs, listeners} =
    fixture(t, {tops: [-900, 60, 2000]})

  listeners.click({target: toggle})
  assert.equal(list.hidden, false)
  assert.equal(toggleAttrs['aria-expanded'], 'true')

  listeners.click({target: {}})
  assert.equal(list.hidden, true)
  assert.equal(toggleAttrs['aria-expanded'], 'false')

  listeners.click({target: toggle})
  listeners.keydown({key: 'Escape'})
  assert.equal(list.hidden, true)
  assert.equal(toggle.focused, true)
})

test('a section inside a part is the one being read, and its part is marked', t => {
  const {hook, links, label} = fixture(t, {tops: [-900, -300, 2000]})
  const [, part] = hook.sections
  const inside = {
    id: 'trump-order', dataset: {rulesSection: 'Trump'}, getBoundingClientRect: () => ({top: -100}),
    parentElement: {closest: selector => selector === '[data-rules-section]' ? part : null},
  }
  hook.sections.splice(2, 0, inside)
  const attrs = {}
  hook.links.push({
    dataset: {section: 'trump-order'}, attrs,
    setAttribute(name, value) { attrs[name] = value },
    removeAttribute(name) { delete attrs[name] },
  })
  hook.update()

  assert.equal(label.textContent, 'Trump')
  assert.equal(attrs['aria-current'], 'location')
  assert.deepEqual(links.map(l => 'data-within' in l.attrs),
    [false, true, false, false, true, false])
  assert.deepEqual(links.map(l => l.attrs['aria-current']), Array(6).fill(undefined))
})

test('collapsed headlines are skipped until the reader opens their disclosure', t => {
  const {hook, label} = fixture(t, {tops: [-900, -300, 2000]})
  const details = {open: false, closest: () => details.open ? null : details}
  hook.sections.splice(2, 0, {
    id: 'trump-order', dataset: {rulesSection: 'Trump'}, getBoundingClientRect: () => ({top: 0}),
    parentElement: details, closest: () => null,
  })
  hook.update()
  assert.equal(label.textContent, 'Card ranks')

  details.open = true
  hook.update()
  assert.equal(label.textContent, 'Trump')

  details.open = false
  hook.update()
  assert.equal(label.textContent, 'Card ranks')
})

test('the Print button prints the page', t => {
  const {listeners, list} = fixture(t, {tops: [400, 1200, 3000]})
  let printed = 0
  globalThis.window.print = () => { printed += 1 }
  listeners.click({target: {closest: selector => selector === '[data-print]' ? {} : null}})
  assert.equal(printed, 1)
  assert.equal(list.hidden, true)
})

test('printing temporarily opens the closed rules disclosures', t => {
  const open = {open: true}
  const closed = {open: false}
  const {listeners} = fixture(t, {tops: [400, 1200, 3000], disclosures: [open, closed]})
  listeners.beforeprint()
  assert.equal(closed.open, true)
  listeners.beforeprint()
  listeners.afterprint()
  assert.equal(closed.open, false)
  assert.equal(open.open, true)
})

// What the hook tells the site analytics, with the dwell timer run by hand.
function tracked(t, options) {
  const timers = []
  const realSet = globalThis.setTimeout, realClear = globalThis.clearTimeout
  globalThis.setTimeout = fn => { timers.push(fn); return timers.length }
  globalThis.clearTimeout = id => { if (id) timers[id - 1] = null }
  t.after(() => { globalThis.setTimeout = realSet; globalThis.clearTimeout = realClear })

  const sent = []
  const built = fixture(t, options)
  // The fixture's hook is a copy of RulesNav: give it LiveView's pushEvent.
  built.hook.pushEvent = (event, payload) => sent.push({event, ...payload})
  const dwell = () => timers.splice(0).forEach(fn => fn && fn())
  return {...built, sent, dwell, timers}
}

test('a section the reader stops on, further than before, is reported once', t => {
  const {hook, sent, dwell} = tracked(t, {tops: [400, 1200, 3000], barTop: 100})
  dwell()
  // The first section is where the page opens: nothing to report.
  assert.deepEqual(sent, [])

  hook.sections[1].getBoundingClientRect = () => ({top: 10})
  hook.update()
  assert.deepEqual(sent, [], 'not before the reader has stayed on it')
  dwell()
  assert.equal(sent.length, 1)
  assert.equal(sent[0].event, 'site_track')
  assert.equal(sent[0].name, 'rules_read')
  assert.deepEqual({...sent[0].data, seconds: 0}, {layout: 2, section: 'cards', index: 2, of: 3, seconds: 0})

  // Back up to the top and down again: already reported.
  hook.sections[1].getBoundingClientRect = () => ({top: 900})
  hook.update()
  hook.sections[1].getBoundingClientRect = () => ({top: 10})
  hook.update()
  dwell()
  assert.equal(sent.length, 1)
})

test('a section scrolled past is not reported; the one stopped on is', t => {
  const {hook, sent, dwell} = tracked(t, {tops: [400, 1200, 3000], barTop: 100})
  hook.sections[1].getBoundingClientRect = () => ({top: 10})
  hook.update()
  hook.sections[2].getBoundingClientRect = () => ({top: 10})
  hook.update()
  dwell()
  assert.deepEqual(sent.map(s => s.data.section), ['online'])
})

test('a tap on a contents link and on Print are reported', t => {
  const {sent, listeners} = tracked(t, {tops: [400, 1200, 3000], barTop: 100})
  globalThis.window.print = () => {}
  const link = (section, inBar) => ({
    closest: selector => {
      if (selector === 'a[data-section]') return {dataset: {section}, closest: () => inBar ? {} : null}
      return null
    },
  })
  listeners.click({target: link('score', true)})
  listeners.click({target: link('bid', false)})
  listeners.click({target: {closest: selector => selector === '[data-print]' ? {} : null}})
  assert.deepEqual(sent.map(s => [s.name, s.data]), [
    ['rules_jump', {section: 'score', from: 'bar'}],
    ['rules_jump', {section: 'bid', from: 'rail'}],
    ['rules_print', {}],
  ])
})

test('once open, deferred parts are laid out one per idle moment, in order', t => {
  const {idle, idles, shownCss, layouts} = fixture(t, {tops: [400, 1200, 3000], deferred: ['cards', 'online']})
  assert.equal(shownCss(), '')
  idle()
  assert.equal(shownCss(), '#rules #cards{content-visibility:visible}')
  assert.equal(layouts(), 1)
  idle()
  assert.match(shownCss(), /#cards\{.*#online\{/)
  idle()
  assert.equal(idles.length, 0)
  assert.equal(layouts(), 2)
})

test('a jump within the page lays out everything left, once', t => {
  const {listeners, idle, idles, shownCss, layouts} = fixture(t, {tops: [400, 1200, 3000], deferred: ['cards', 'online']})
  const anchor = {closest: selector => selector === 'a[href^="#"]' ? {} : null}
  listeners.click({target: {closest: () => null}})
  assert.equal(shownCss(), '')
  listeners.click({target: anchor})
  listeners.click({target: anchor})
  assert.equal(shownCss(), '#rules section{content-visibility:visible}')
  assert.equal(layouts(), 1)
  idle()
  assert.equal(idles.length, 0)
  assert.equal(shownCss(), '#rules section{content-visibility:visible}')
})

test('opened at a section, or moved to one by Back or the address bar, everything is laid out', t => {
  const opened = fixture(t, {tops: [400, 1200, 3000], hash: '#score', deferred: ['cards']})
  assert.equal(opened.shownCss(), '#rules section{content-visibility:visible}')
  assert.equal(opened.idles.length, 0)
  opened.hook.destroyed()

  const moved = fixture(t, {tops: [400, 1200, 3000], deferred: ['cards']})
  moved.listeners.popstate()
  assert.equal(moved.shownCss(), '#rules section{content-visibility:visible}')
})

test('a contents link opens a collapsed disclosure and focuses the destination', t => {
  const details = {open: false, closest: () => details.open ? null : details}
  let focused = false
  const target = {
    parentElement: details, closest: () => null, tabIndex: -1,
    focus: opts => { focused = opts.preventScroll },
  }
  const anchor = {
    hash: '#reneging', dataset: {section: 'reneging'},
    closest: selector => ({
      '.learn-bar': {},
      'a[href^="#"]': anchor,
      'a[data-section]': anchor,
    })[selector],
  }
  const {listeners, toggle, list} = fixture(t, {tops: [400, 1200, 3000], targets: {reneging: target}})
  listeners.click({target: toggle})
  listeners.click({target: anchor, ctrlKey: true})
  assert.equal(details.open, false, 'a jump in another tab leaves this disclosure closed')
  listeners.click({target: anchor})
  assert.equal(details.open, true)
  assert.equal(list.hidden, true)
  assert.equal(focused, true)
})

test('an incoming anchor opens and scrolls to a previously hidden rule', t => {
  const details = {open: false, closest: () => details.open ? null : details}
  const scrolls = []
  const target = {
    parentElement: details, closest: () => null, getBoundingClientRect: () => ({top: 0}),
    scrollIntoView: opts => scrolls.push(opts),
  }
  const {listeners} = fixture(t, {
    tops: [400, 1200, 3000], hash: '#reneging', targets: {reneging: target},
  })
  assert.equal(details.open, true)
  details.open = false
  listeners.popstate()
  assert.equal(details.open, true)
  assert.equal(scrolls.length, 2)
})

test('the server-driven way on goes to the next section once its exercise is open', t => {
  const details = {open: false, closest: () => details.open ? null : details}
  const target = {parentElement: details, closest: () => null}
  const {events, listeners} = fixture(t, {
    tops: [400, 1200, 3000], targets: {reneging: target},
  })
  const nextLink = {
    closest: selector => selector === 'a[href^="#"]' ? nextLink : null,
    matches: selector => selector === '.play-next[phx-click]',
  }
  let prevented = false
  listeners.click({target: nextLink, preventDefault: () => { prevented = true }})
  assert.equal(prevented, true)
  assert.equal(details.open, false)

  events['rules:play-along-next']({id: 'reneging'})
  assert.equal(details.open, true)
  assert.equal(window.location.hash, '#reneging')
})

test('an exercise opened by its row is brought into view, moving no more than needed', t => {
  // The window is 800 tall; the bar and the margins leave 60 to 784.
  const box = {top: 0, bottom: 0}
  const play = {getBoundingClientRect: () => box}
  const {events, scrolls} = fixture(t, {tops: [400, 1200, 3000], targets: {'play-bidding': play}})
  const outer = globalThis.getComputedStyle
  globalThis.getComputedStyle = el =>
    el === play ? {scrollMarginTop: '60px', scrollMarginBottom: '16px'} : outer(el)
  const shown = (top, bottom) => {
    Object.assign(box, {top, bottom})
    scrolls.length = 0
    events['rules:play-along-shown']({id: 'play-bidding'})
    return scrolls.map(scroll => scroll.top)
  }
  assert.deepEqual(shown(100, 700), [], 'all in view: nothing moves')
  assert.deepEqual(shown(60, 784), [])
  assert.deepEqual(shown(700, 1300), [516], 'its end comes up to the bottom')
  assert.deepEqual(shown(20, 600), [-40], 'its title comes down under the bar')
  assert.deepEqual(shown(700, 1500), [640], 'taller than the room: its title to the top')
  assert.deepEqual(shown(90, 800), [16], 'nearly as tall: its end still fits')
  events['rules:play-along-shown']({id: 'play-gone'})
})

// An open exercise the server's answer makes taller: its box before and
// after, its table, and what was tapped (still on the page or not).
function grown(t, {before, after, table, tapped}) {
  let box = before
  const tableEl = {getBoundingClientRect: () => ({top: table})}
  const play = {
    id: 'play-discarding', classList: {contains: name => name === 'play-open'},
    getBoundingClientRect: () => ({...box, height: box.bottom - box.top}),
    querySelector: selector => selector === '.play-table' ? tableEl : null,
    contains: el => el === tapped,
  }
  const {hook, scrolls, listeners} = fixture(t, {tops: [400, 1200, 3000], targets: {'play-discarding': play}})
  const outer = globalThis.getComputedStyle
  globalThis.getComputedStyle = el =>
    el === play ? {scrollMarginTop: '60px', scrollMarginBottom: '16px'} : outer(el)
  const inner = hook.el.querySelector
  hook.el.querySelector = selector => selector === '.play-open' ? play : inner(selector)
  if (tapped) {
    listeners.click({target: {closest: selector => selector === '.play button, .play a' ? tapped : null}})
  }
  hook.beforeUpdate()
  box = after
  hook.updated()
  return scrolls.map(scroll => scroll.top)
}

test('a tap that makes the exercise taller brings its new end into view', t => {
  // The window is 800 tall: the exercise may show from 60 to 784.
  assert.deepEqual(grown(t, {before: {top: 100, bottom: 780}, after: {top: 100, bottom: 900}, table: 300}), [116])
})

test('what was tapped stays under the bar; if it is gone, the table does', t => {
  const row = {isConnected: true, getBoundingClientRect: () => ({top: 130})}
  assert.deepEqual(
    grown(t, {before: {top: -400, bottom: 180}, after: {top: -400, bottom: 900}, table: -200, tapped: row}),
    [70])
  const gone = {isConnected: false, getBoundingClientRect: () => ({top: 700})}
  assert.deepEqual(
    grown(t, {before: {top: 0, bottom: 780}, after: {top: 0, bottom: 1100}, table: 160, tapped: gone}),
    [100])
})

test('an exercise that did not grow, or already ends in view, moves nothing', t => {
  assert.deepEqual(grown(t, {before: {top: 100, bottom: 780}, after: {top: 100, bottom: 600}, table: 300}), [])
  assert.deepEqual(grown(t, {before: {top: 100, bottom: 500}, after: {top: 100, bottom: 700}, table: 300}), [])
  // The table is already at the bar: there is nowhere to go.
  assert.deepEqual(grown(t, {before: {top: -100, bottom: 780}, after: {top: -100, bottom: 900}, table: 60}), [])
})

test('an exercise only just opened is left to the way it was opened', t => {
  const {hook, scrolls} = fixture(t, {tops: [400, 1200, 3000]})
  const inner = hook.el.querySelector
  hook.el.querySelector = selector => selector === '.play-open' ? null : inner(selector)
  hook.beforeUpdate()
  hook.updated()
  assert.deepEqual(scrolls, [])
})

// An exercise as the page has it: `.play` holding its toggle, open or not.
function exercise(name, open) {
  const scrolls = []
  const scene = {
    classList: {contains: name => name === 'play-open' && open},
    querySelector: selector => selector === '.play-toggle'
      ? {getAttribute: attr => attr === 'phx-value-scene' ? name : null}
      : null,
  }
  const target = {
    parentElement: null, closest: selector => selector === '.play' ? scene : null,
    getBoundingClientRect: () => ({top: 0}), scrollIntoView: () => scrolls.push(true),
  }
  return {target, scrolls}
}

test('opened at a closed exercise, the page asks for it and goes to it once open', t => {
  const {target, scrolls} = exercise('reneging', false)
  const pushed = []
  mountWithPush(t, {hash: '#play-reneging', targets: {'play-reneging': target}}, pushed)
  assert.deepEqual(pushed.map(([name, payload]) => [name, payload]),
    [['play_along_open', {scene: 'reneging'}]])
  pushed[0][2]()
  assert.equal(scrolls.length, 1)
})

test('an exercise already open is not asked for again', t => {
  const {target} = exercise('reneging', true)
  const pushed = []
  mountWithPush(t, {hash: '#play-reneging', targets: {'play-reneging': target}}, pushed)
  assert.deepEqual(pushed.filter(([name]) => name === 'play_along_open'), [])
})

// `fixture` with the hook's pushEvent recorded from the first moment.
function mountWithPush(t, options, pushed) {
  RulesNav.pushEvent = (...args) => pushed.push(args)
  t.after(() => { delete RulesNav.pushEvent })
  return fixture(t, {tops: [400, 1200, 3000], ...options}).hook
}

test('leaving the page removes the marks and stops laying out', t => {
  const {hook, idle, head, listeners} = fixture(t, {tops: [400, 1200, 3000], deferred: ['cards', 'online']})
  idle()
  hook.destroyed()
  assert.equal(head.style, null)
  idle()
  assert.equal(head.style, null)
  assert.equal(listeners.hashchange, undefined)
})

test('a jump made over guessed heights keeps the heading where it was on screen', t => {
  // The guessed heights above #score were 900 px too tall: once laid out
  // the heading sits 900 px higher, unless the browser anchors the scroll.
  let top = 0
  const score = {getBoundingClientRect: () => ({top})}
  const opened = fixture(t, {tops: [400, 1200, 3000], hash: '#score', deferred: ['cards'],
    targets: {score}, onLayout: () => { top = -900 }})
  assert.deepEqual(opened.scrolls, [{top: -900, behavior: 'instant'}])
  opened.hook.destroyed()

  // Chrome and Firefox anchor the scroll themselves: nothing moves, no scroll.
  top = 0
  const anchored = fixture(t, {tops: [400, 1200, 3000], hash: '#score', deferred: ['cards'], targets: {score}})
  assert.deepEqual(anchored.scrolls, [])
  anchored.hook.destroyed()

  // Everything already laid out: the browser's own jump stands.
  const settled = fixture(t, {tops: [400, 1200, 3000], hash: '#score', targets: {score},
    onLayout: () => { top = -900 }})
  settled.listeners.hashchange()
  assert.deepEqual(settled.scrolls, [])
})
