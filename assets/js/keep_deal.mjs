// The keep play-along on the rules page (PlayAlongComponents.discarding/1).
// Once Confirm Keep is taken, everyone's discards fade, what each player
// kept closes up, and the dealer deals each seat back up to five, from the
// dealer's left, as At a glance does (hand_replay.mjs).
//
// The page renders the table before and after; this hook only moves the
// cards from one to the other. Every card is keyed (data-flip). One the
// patch took away is a discard: a copy of it fades where it was. One the
// patch kept slides from where it was. One it added is dealt from the deck
// (data-deck): data-deal is the seat's place in the deal and
// data-deal-card the card's place in what that seat is dealt.

export const TIMING = {
  discard: 320, // the discards leaving
  close: 300, // what is kept closing up
  card: 340, // a card's flight from the deck
  stagger: 90, // between the cards dealt to one seat
  seat: 240, // after a seat's last card, before the next seat's first
}

const EASE = 'cubic-bezier(.2, .8, .3, 1)'

// When each dealt card leaves the deck, counted from the first: `counts`
// is how many each seat is dealt, in the order dealt.
export function dealTimes(counts, t = TIMING) {
  let at = 0
  return counts.map(count => {
    const times = Array.from({length: count}, (_, card) => at + card * t.stagger)
    at += Math.max(0, count - 1) * t.stagger + t.seat
    return times
  })
}

// How long the whole keep takes on screen, `times` as dealTimes gives them.
export function duration(times, t = TIMING) {
  const last = Math.max(0, ...times.flat())
  return dealStart(t) + last + t.card
}

const dealStart = t => t.discard + t.close / 2

const middle = box => ({x: box.left + box.width / 2, y: box.top + box.height / 2})

export const KeepDeal = {
  beforeUpdate() {
    this.was = this.el.dataset.stage
    this.origin = this.el.querySelector('.play-body')?.getBoundingClientRect()
    this.before = new Map(
      [...this.el.querySelectorAll('[data-flip]')].map(card => [
        card.dataset.flip,
        {box: card.getBoundingClientRect(), copy: card.cloneNode(true)},
      ])
    )
  },

  updated() {
    const {was, before, origin} = this
    this.before = null
    if (was !== 'turn' || this.el.dataset.stage !== 'done' || !origin) return
    if (window.matchMedia?.('(prefers-reduced-motion: reduce)').matches) return
    this.deal(before, origin)
  },

  destroyed() {
    clearTimeout(this.timer)
  },

  deal(before, origin) {
    const body = this.el.querySelector('.play-body')
    const table = this.el.querySelector('.play-table')
    const deck = this.el.querySelector('[data-deck]')
    if (!body || !table || !deck) return
    const now = new Map([...this.el.querySelectorAll('[data-flip]')].map(card => [card.dataset.flip, card]))

    // The discards: a copy of each where it was, going a little toward
    // the middle of the table as it fades.
    const centre = middle(table.getBoundingClientRect())
    for (const [key, {box, copy}] of before) {
      if (now.has(key)) continue
      copy.removeAttribute('data-flip')
      copy.setAttribute('aria-hidden', 'true')
      copy.classList.add('play-gone')
      Object.assign(copy.style, {
        left: `${box.left - origin.left}px`,
        top: `${box.top - origin.top}px`,
        width: `${box.width}px`,
        height: `${box.height}px`,
      })
      body.append(copy)
      const seen = middle(box)
      const far = Math.hypot(centre.x - seen.x, centre.y - seen.y) || 1
      const reach = Math.min(18, far) / far
      const to = `translate(${(centre.x - seen.x) * reach}px, ${(centre.y - seen.y) * reach}px) scale(0.7)`
      copy
        .animate([{opacity: 1}, {transform: to, opacity: 0}], {
          duration: TIMING.discard,
          easing: 'ease-in',
          fill: 'forwards',
        })
        .finished.then(() => copy.remove(), () => copy.remove())
    }

    // What was kept slides to where it now rests.
    for (const [key, card] of now) {
      const was = before.get(key)
      if (!was) continue
      const from = middle(was.box)
      const box = card.getBoundingClientRect()
      const to = middle(box)
      const scale = box.width ? was.box.width / box.width : 1
      if (Math.abs(from.x - to.x) < 0.5 && Math.abs(from.y - to.y) < 0.5 && Math.abs(scale - 1) < 0.01) continue
      card.animate(
        [{transform: `translate(${from.x - to.x}px, ${from.y - to.y}px) scale(${scale})`}, {transform: 'none'}],
        {duration: TIMING.close, delay: TIMING.discard / 2, easing: EASE, fill: 'backwards'}
      )
    }

    // The deal, seat after seat.
    const dealt = [...now.values()].filter(card => card.dataset.deal !== undefined)
    const counts = []
    for (const card of dealt) {
      const seat = Number(card.dataset.deal)
      counts[seat] = (counts[seat] || 0) + 1
    }
    const times = dealTimes(Array.from(counts, count => count || 0))
    const from = middle(deck.getBoundingClientRect())
    const deckWidth = deck.getBoundingClientRect().width
    for (const card of dealt) {
      const box = card.getBoundingClientRect()
      const to = middle(box)
      const scale = box.width ? deckWidth / box.width : 1
      const at = times[Number(card.dataset.deal)][Number(card.dataset.dealCard)] ?? 0
      card.animate(
        [
          {transform: `translate(${from.x - to.x}px, ${from.y - to.y}px) scale(${scale})`, opacity: 0},
          {opacity: 1, offset: 0.12},
          {transform: 'none', opacity: 1},
        ],
        {duration: TIMING.card, delay: dealStart(TIMING) + at, easing: EASE, fill: 'backwards'}
      )
    }

    // The note and the way on wait for the deal.
    this.el.dataset.dealing = ''
    clearTimeout(this.timer)
    this.timer = setTimeout(() => delete this.el.dataset.dealing, duration(times))
  },
}
