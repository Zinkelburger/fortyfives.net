// The rules page replay (PageHTML.seats/1) shows one caption at a time
// beside a table, playback controls, and the phase buttons.
// It plays the example hand on the table, as RulesGuide.replay/0 gives it.
// The cards in hand stay blank. They are dealt from the deck by the dealer,
// the players say their bids, the kitty goes to the high bidder, everyone
// discards and is dealt back up to five, the five tricks are played to the
// middle, each card turning up as it lands, and go to whoever takes them,
// and the score shows.
//
// A speed button (1×, 1.5×, 2×) divides every wait and flight; the choice
// is kept in the browser.
//
// The line of the step on the table is marked. Picking a line, or Back or
// Next, puts the table as it is when that step begins, plays the step and
// stops; Play carries on from wherever the table is to the end of the hand.
//
// The page renders every word the hand shows; this script only shows them
// in turn and moves the cards. A card is moved by putting it where it
// belongs in the page and sliding it there from where it was (FLIP), so the
// layout decides every resting place and a resize needs no care.

export const TIMING = {
  settle: 1500, // Setup marked, the table as dealt, before anything moves
  card: 450, // a card's flight
  stagger: 80, // between the cards dealt to one seat
  seat: 600, // between seats, in the deal
  redeal: 550, // between seats, dealing back up to five
  bid: 1100, // between bids
  trump: 1500, // the bid that won, alone
  kitty: 1000, // the kitty to the high bidder
  discard: 600, // the discards leaving
  play: 650, // between the cards of a trick: a flight and a turn
  turn: 180, // a played card turning up
  won: 900, // the trick, with its best card marked
  take: 600, // the trick to its winner
  next: 500, // before the next trick is led
  rest: 3000, // the table at the end of a step, before the next one
  lead: 1000, // a step's line marked, before its first move
}

// The speeds the player offers, in the order its speed button steps
// through them. Every wait and every flight is divided by the speed.
export const SPEEDS = [1, 1.5, 2]
export const speedAfter = speed => SPEEDS[(SPEEDS.indexOf(speed) + 1) % SPEEDS.length]
const SPEED_KEY = 'rulesReplaySpeed'

function savedSpeed() {
  try {
    const speed = Number(localStorage.getItem(SPEED_KEY))
    return SPEEDS.includes(speed) ? speed : SPEEDS[0]
  } catch {
    return SPEEDS[0]
  }
}

const HAND = 5
const KITTY = 3
const EASE = 'cubic-bezier(.2, .8, .3, 1)'

// The seats in turn order from the dealer's left, the dealer last.
export function turnOrder(seats, dealer) {
  const start = seats.indexOf(dealer) + 1
  return seats.map((_, index) => seats[(start + index) % seats.length])
}

// The hand as beats in order. A beat is one thing happening at the table
// (`act`, at a `seat`) in one of the five steps, and the `wait` after it.
// Play first holds on Setup, the table as dealt. Between two steps the
// table rests, then the next step's line is marked a moment before anything
// moves (`begin`).
export function beats(hand, t = TIMING) {
  const round = turnOrder(hand.seats, hand.dealer)
  const list = []
  const add = (step, act, wait, more = {}) => list.push({step, act, wait, ...more})

  add(0, 'begin', t.settle)
  add(1, 'gather', t.card + 100)
  round.forEach(seat => add(1, 'deal', t.seat, {seat, count: HAND}))
  add(1, 'deal', t.seat + t.rest, {seat: 'kitty', count: KITTY})

  add(2, 'begin', t.lead)
  hand.bids.forEach(({seat}) => add(2, 'say', t.bid, {seat}))
  add(2, 'bid', t.trump + t.rest, {seat: hand.bidder})

  add(3, 'begin', t.lead)
  add(3, 'kitty', t.kitty, {seat: hand.bidder})
  add(3, 'discard', t.card, {kept: hand.kept})
  round.forEach((seat, index) => {
    const last = index === round.length - 1
    add(3, 'deal', t.redeal + (last ? t.rest : 0), {seat, count: HAND - hand.kept[seat]})
  })

  add(4, 'begin', t.lead)
  hand.tricks.forEach((trick, index) => {
    const last = index === hand.tricks.length - 1
    trick.plays.forEach(seat => add(4, 'play', t.play, {seat, trick: index}))
    add(4, 'win', t.won, {seat: trick.winner})
    add(4, 'take', last ? t.rest : t.next, {seat: trick.winner})
  })

  add(5, 'begin', t.lead)
  add(5, 'score', 0)
  return list
}

// The place in the beats where `step` begins.
export function stepStart(list, step) {
  const index = list.findIndex(beat => beat.step >= step)
  return index === -1 ? list.length : index
}

// The step Back shows from `step`, and the step Next shows.
export const stepBefore = step => Math.max(0, step - 1)
export const stepAfter = (step, last) => Math.min(last, step + 1)

// A wait that Pause holds and Resume lets run out. One wait at a time.
// `rescale` stretches what is left of it (a new speed). `stop` ends the
// wait under way: its promise rejects with STOPPED.
export const STOPPED = Symbol('stopped')

export function pausable({setTimeout: set, clearTimeout: clear, now}) {
  let wait = null
  let paused = false
  const arm = () => {
    const current = wait
    current.since = now()
    current.timer = set(() => { wait = null; current.resolve() }, current.left)
  }
  return {
    sleep(ms) {
      return new Promise((resolve, reject) => {
        wait = {left: ms, resolve, reject}
        if (!paused) arm()
      })
    },
    pause() {
      if (paused) return
      paused = true
      if (!wait) return
      clear(wait.timer)
      wait.left = Math.max(0, wait.left - (now() - wait.since))
    },
    resume() {
      if (!paused) return
      paused = false
      if (wait) arm()
    },
    rescale(factor) {
      if (!wait) return
      if (paused) { wait.left *= factor; return }
      clear(wait.timer)
      wait.left = Math.max(0, wait.left - (now() - wait.since)) * factor
      arm()
    },
    stop() {
      paused = false
      if (!wait) return
      clear(wait.timer)
      const {reject} = wait
      wait = null
      reject(STOPPED)
    },
  }
}

// Where an element is: the middle of it as `seen`, and the middle of where
// it comes to `rest` once a flight under way (a translation) has ended.
function place(el) {
  const box = el.getBoundingClientRect()
  const seen = {x: box.left + box.width / 2, y: box.top + box.height / 2}
  const flight = new DOMMatrixReadOnly(getComputedStyle(el).transform)
  return {seen, rest: {x: seen.x - flight.m41, y: seen.y - flight.m42}}
}

const near = (a, b) => Math.abs(a.x - b.x) < 0.5 && Math.abs(a.y - b.y) < 0.5

// The button's label in each state: nothing played yet, playing, held by
// Pause, stopped at the end of a step, and the hand over.
const LABELS = {idle: 'Watch a hand', playing: 'Pause', paused: 'Play', stopped: 'Play', done: 'Replay'}
const CARD = '.learn-seat-card'
const SETUP = 0

export const HandReplay = {
  mounted() {
    const el = this.el
    this.hand = JSON.parse(el.dataset.hand)
    this.beats = beats(this.hand)
    this.last = this.beats[this.beats.length - 1].step
    this.table = el.querySelector('.learn-seats-table')
    this.stage = el.querySelector('.learn-player-stage')
    this.setup = this.table.innerHTML
    this.faces = el.querySelector('[data-replay-faces]')
    this.button = el.querySelector('[data-replay-button]')
    this.label = el.querySelector('[data-replay-label]')
    this.back = el.querySelector('[data-replay-back]')
    this.next = el.querySelector('[data-replay-next]')
    this.speedButton = el.querySelector('[data-replay-speed]')
    this.caption = el.querySelector('[data-replay-caption]')
    this.phaseName = this.caption.querySelector('strong')
    this.phaseText = this.caption.querySelector('span')
    this.live = el.querySelector('[data-replay-live]')
    this.phases = el.querySelector('.learn-steps')
    this.lines = [...this.phases.querySelectorAll('[data-replay-step]')]
    this.still = window.matchMedia?.('(prefers-reduced-motion: reduce)')
    this.clock = pausable({
      setTimeout: (fn, ms) => setTimeout(fn, ms),
      clearTimeout: id => clearTimeout(id),
      now: () => performance.now(),
    })

    this.onClick = event => {
      const target = event.target
      if (this.speedButton.contains(target)) return this.setSpeed(speedAfter(this.speed))
      if (this.button.contains(target)) this.press()
      else if (this.back.contains(target)) this.show(stepBefore(this.step))
      else if (this.next.contains(target)) this.show(stepAfter(this.step, this.last))
      else {
        const line = target.closest?.('[data-replay-step]')
        if (!line) return
        this.show(Number(line.dataset.replayStep))
      }
      this.reveal()
    }

    // Paper gets the table as dealt.
    this.onPrint = () => this.reset()

    el.addEventListener('click', this.onClick)
    window.addEventListener('beforeprint', this.onPrint)
    this.cursor = 0
    this.until = null
    this.showStep(SETUP, {quiet: true})
    this.setState('idle')
    this.setSpeed(savedSpeed(), {save: false})
    for (const control of [this.button, this.back, this.next, this.speedButton, this.caption, this.phases]) {
      control.hidden = false
    }
  },

  destroyed() {
    this.clock.stop()
    this.el.removeEventListener('click', this.onClick)
    window.removeEventListener('beforeprint', this.onPrint)
  },

  setState(state) {
    this.state = state
    this.el.dataset.replay = state
    this.label.textContent = LABELS[state]
  },

  // Takes effect at once, on the wait and the flights under way too, and
  // is kept for the next visit.
  setSpeed(speed, {save = true} = {}) {
    const was = this.speed
    this.speed = speed
    if (was && was !== speed) {
      this.clock.rescale(was / speed)
      for (const flight of this.flights()) flight.playbackRate *= speed / was
    }
    this.speedButton.textContent = `${speed}×`
    this.speedButton.setAttribute('aria-label', `Speed ${speed}×`)
    if (!save) return
    try { localStorage.setItem(SPEED_KEY, String(speed)) } catch {}
  },

  // The table as dealt, as the page rendered it.
  reset() {
    this.clock.stop()
    this.watchingFromStart = false
    this.table.innerHTML = this.setup
    this.cursor = 0
    this.until = null
    this.showStep(SETUP)
    this.setState('idle')
  },

  // The button: pause, or play on to the end of the hand from where the
  // table is. After the score, from Setup again.
  async press() {
    if (this.state === 'playing') {
      this.clock.pause()
      this.flights().filter(flight => flight.playState === 'running').forEach(flight => flight.pause())
      return this.setState('paused')
    }
    this.until = null
    if (this.state === 'paused') {
      this.setState('playing')
      this.flights().filter(flight => flight.playState === 'paused').forEach(flight => flight.play())
      return this.clock.resume()
    }
    if (this.state === 'done') await this.cue(SETUP)
    if (this.cursor === 0) {
      this.watchingFromStart = true
      this.track('started')
    }
    this.run()
  },

  // Shows one step: the table as it is when the step begins, then the step
  // played, then a stop. Setup is the table as dealt.
  async show(step) {
    this.watchingFromStart = false
    if (step === SETUP) return this.reset()
    // Stopped where the step begins, the table is already as it should be.
    const there = ['idle', 'stopped'].includes(this.state) && this.cursor === stepStart(this.beats, step)
    if (!there) await this.cue(step)
    // A step that was asked for starts at once.
    if (this.beats[this.cursor].act === 'begin') this.cursor += 1
    this.until = step
    this.run()
  },

  // Puts the table as it is when `step` begins, at once: the earlier beats
  // without their flights or their waits.
  async cue(step) {
    this.clock.stop()
    this.table.innerHTML = this.setup
    this.cursor = stepStart(this.beats, step)
    this.instant = true
    for (const beat of this.beats.slice(0, this.cursor)) await this[beat.act](beat)
    this.instant = false
  },

  // Plays the beats from the cursor, to the end of the step `until` or of
  // the hand. A beat is the method under "The beats" of its name.
  async run() {
    this.setState('playing')
    try {
      while (this.cursor < this.beats.length) {
        const beat = this.beats[this.cursor]
        if (this.until !== null && beat.step > this.until) break
        this.showStep(beat.step)
        await this[beat.act](beat)
        await this.clock.sleep(beat.wait / this.speed)
        this.cursor += 1
      }
    } catch (reason) {
      // Stopped: another step was picked, or the page was left.
      if (reason !== STOPPED) throw reason
      return
    }
    this.setState(this.cursor < this.beats.length ? 'stopped' : 'done')
    if (this.state === 'done' && this.watchingFromStart) {
      this.watchingFromStart = false
      this.track('done')
    }
  },

  track(stage) {
    if (this.stages?.has(stage)) return
    this.stages ??= new Set()
    this.stages.add(stage)
    this.pushEvent('site_track', {name: 'rules_replay', data: {stage}})
  },

  // Marks the line of the step on the table, and says it to a screen
  // reader.
  showStep(step, {quiet = false} = {}) {
    if (step === this.step) return
    this.step = step
    this.el.dataset.step = step
    this.back.disabled = step === SETUP
    this.next.disabled = step === this.last
    for (const line of this.lines) {
      const current = Number(line.dataset.replayStep) === step
      line.classList.toggle('is-current', current)
      if (current) line.setAttribute('aria-current', 'step')
      else line.removeAttribute('aria-current')
      if (current) {
        this.phaseName.textContent = line.querySelector('button').textContent.trim() + '.'
        this.phaseText.textContent = line.querySelector('span').textContent.trim()
        if (!quiet) {
          this.live.textContent = this.caption.textContent.replace(/\s+/g, ' ').trim()
          this.follow(this.caption)
        }
      }
    }
  },

  // Brings the line of the step on the table into the window when it is
  // below it, only as far as leaves the whole table in the window.
  follow(line) {
    const stage = this.stage.getBoundingClientRect()
    if (stage.bottom <= 0 || stage.top >= window.innerHeight) return
    const under = line.getBoundingClientRect().bottom - window.innerHeight
    const room = stage.top - (parseFloat(getComputedStyle(this.el).scrollMarginTop) || 0)
    const by = Math.min(under, room)
    if (by > 0) window.scrollBy({top: by, behavior: this.still?.matches ? 'auto' : 'smooth'})
  },

  // Brings the table into the window when a tap on a line further down
  // would play it out of sight.
  reveal() {
    const box = this.table.getBoundingClientRect()
    if (box.top >= 0 && box.bottom <= window.innerHeight) return
    this.el.scrollIntoView({block: 'start', behavior: this.still?.matches ? 'auto' : 'smooth'})
  },

  // ---- The table --------------------------------------------------------

  find(selector) { return this.table.querySelector(selector) },
  // The cards' animations, so Pause and the speed reach them too.
  flights() { return this.table.getAnimations({subtree: true}) },
  seat(seat) { return this.find(`[data-seat="${seat}"]`) },
  row(seat) { return this.seat(seat).querySelector('.learn-seat-cards') },
  cards(seat) { return [...this.row(seat).querySelectorAll(CARD)] },
  slots() { return [...this.table.querySelectorAll('[data-slot]')] },

  // Cards go before the row's count for screen readers.
  put(card, seat) {
    const row = this.row(seat)
    row.insertBefore(card, row.querySelector('.sr-only'))
  },

  // Changes the page and slides every card the change moved from where it
  // was seen to where it now rests. A card still in flight to a place the
  // change left alone flies on. Cards the change returns are new: they come
  // from the deck, one after another.
  move(change) {
    const all = () => [...this.table.querySelectorAll(CARD)]
    const before = new Map(all().map(card => [card, place(card)]))
    const dealt = change() || []
    if (this.instant || this.still?.matches) return
    const deck = place(this.find('[data-replay-deck]')).seen
    for (const card of all()) {
      const was = before.get(card)
      const {rest} = place(card)
      if (was && near(was.rest, rest)) continue
      card.getAnimations().forEach(animation => animation.cancel())
      const from = was ? was.seen : deck
      const delay = Math.max(0, dealt.indexOf(card)) * TIMING.stagger / this.speed
      card.animate(
        [{transform: `translate(${from.x - rest.x}px, ${from.y - rest.y}px)`}, {transform: 'none'}],
        {duration: TIMING.card / this.speed, delay, easing: EASE, fill: 'backwards'}
      )
    }
  },

  // Slides cards away to a point, fading, and leaves them there.
  leave(cards, point, scale = 1) {
    if (this.instant || this.still?.matches) return cards.forEach(card => { card.style.visibility = 'hidden' })
    for (const card of cards) {
      const {seen} = place(card)
      card.animate(
        [
          {opacity: 1},
          {transform: `translate(${point.x - seen.x}px, ${point.y - seen.y}px) scale(${scale})`, opacity: 0},
        ],
        {duration: TIMING.card / this.speed, easing: 'ease-in', fill: 'forwards'}
      )
    }
  },

  // The length of a flight, for a beat that waits one out.
  flight(ms) {
    if (this.instant) return Promise.resolve()
    return this.clock.sleep(this.still?.matches ? 0 : ms / this.speed)
  },

  // ---- The beats --------------------------------------------------------

  // A step's line is marked; nothing moves yet.
  begin() {},

  // The cards on the table go back to the dealer's deck.
  async gather() {
    this.find('[data-replay-dealer]').hidden = false
    const cards = [...this.table.querySelectorAll(CARD)]
    this.leave(cards, place(this.find('[data-replay-deck]')).seen)
    await this.flight(TIMING.card)
    cards.forEach(card => card.remove())
  },

  deal({seat, count}) {
    this.move(() => Array.from({length: count}, () => {
      const card = document.createElement('span')
      card.className = 'learn-seat-card'
      this.put(card, seat)
      return card
    }))
  },

  say({seat}) {
    this.seat(seat).querySelector('[data-replay-say]').hidden = false
  },

  // Only the bid that won stays, with its trump.
  bid({seat}) {
    this.table.querySelectorAll('[data-replay-say]').forEach(said => { said.hidden = true })
    this.seat(seat).querySelector('[data-replay-bid]').hidden = false
  },

  kitty({seat}) {
    this.seat('kitty').classList.add('is-taken')
    this.move(() => { this.cards('kitty').forEach(card => this.put(card, seat)) })
  },

  // Every seat's discards go a little toward the middle and fade; what is
  // kept closes up.
  async discard({kept}) {
    const middle = place(this.table).seen
    const gone = []
    for (const seat of this.hand.seats) {
      for (const card of this.cards(seat).slice(kept[seat])) {
        const {seen} = place(card)
        const far = Math.hypot(middle.x - seen.x, middle.y - seen.y) || 1
        const reach = Math.min(18, far) / far
        const point = {x: seen.x + (middle.x - seen.x) * reach, y: seen.y + (middle.y - seen.y) * reach}
        this.leave([card], point, 0.7)
        gone.push(card)
      }
    }
    await this.flight(TIMING.discard)
    this.move(() => { gone.forEach(card => card.remove()) })
  },

  // The card goes to the middle face down and turns up when it lands.
  play({seat, trick}) {
    const card = this.cards(seat).pop()
    this.move(() => { this.find(`[data-slot="${seat}"]`).append(card) })
    const flight = card.getAnimations()[0]
    if (!flight) return this.turnUp(card, seat, trick)
    const up = () => { if (card.isConnected) this.turnUp(card, seat, trick) }
    flight.finished.then(up, up)
  },

  // A played card shows its face, as the page rendered it.
  turnUp(card, seat, trick) {
    const face = this.faces?.querySelector(`[data-face="${trick}-${seat}"] .learn-card`)
    if (!face || card.classList.contains('is-up')) return
    card.classList.add('is-up')
    card.append(face.cloneNode(true))
    if (this.instant || this.still?.matches) return
    card.animate([{transform: 'scaleX(0)'}, {transform: 'none'}], {duration: TIMING.turn / this.speed, easing: 'ease-out'})
  },

  win({seat}) {
    this.find(`[data-slot="${seat}"] ${CARD}`).classList.add('is-best')
  },

  // The trick goes to the seat that took it and lies there face down.
  async take({seat}) {
    const trick = document.createElement('span')
    trick.className = 'learn-seat-trick'
    trick.style.visibility = 'hidden'
    this.seat(seat).querySelector('[data-replay-tricks]').append(trick)
    const cards = this.slots().flatMap(slot => [...slot.querySelectorAll(CARD)])
    this.leave(cards, place(trick).seen)
    await this.flight(TIMING.take)
    cards.forEach(card => card.remove())
    trick.style.visibility = ''
  },

  score() {
    this.find('[data-replay-score]').hidden = false
  },
}
