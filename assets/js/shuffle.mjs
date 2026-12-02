// Between hands, under "Next hand in", the pack is shuffled: split in two,
// riffled together a card at a time from each half, and squared up, over
// and over until the next deal. The cards are the backs the deal uses; the
// element is decoration and hidden from assistive tech. It stops in a
// hidden tab and does not run with reduced motion (the pack just sits).

export const RIFFLE = {
  cards: 8,
  duration: 1500,
  split: 0.2, // the halves apart
  first: 0.3, // the first card falls
  gap: 0.042, // between cards falling
  fall: 0.07, // one card's fall
  square: 0.86, // the pack tapped square
}

const r = n => Math.round(n * 100) / 100

// The keyframes for card `i` (0 at the bottom of the shuffled pack). Cards
// alternate halves, so falling in order interleaves them.
export function riffleFrames(i, t = RIFFLE) {
  const side = i % 2 ? 1 : -1
  const height = -i * 1.1 // px: the pack's thickness
  const inHalf = -Math.floor(i / 2) * 1.4
  const stacked = `translate(0px, ${r(height)}px) rotate(0deg)`
  const apart = `translate(${side * 74}%, ${r(inHalf - 12)}px) rotate(${side * 13}deg)`
  const falls = t.first + i * t.gap
  return [
    {transform: stacked, offset: 0},
    {transform: apart, offset: t.split, easing: 'cubic-bezier(.3, 0, .2, 1)'},
    {transform: apart, offset: r(falls)},
    {transform: `translate(${side * 4}%, ${r(height - 3)}px) rotate(${side * 2}deg)`, offset: r(falls + t.fall * 0.7)},
    {transform: stacked, offset: r(falls + t.fall)},
    {transform: stacked, offset: t.square},
    {transform: `translate(0px, ${r(height - 7)}px) rotate(0deg)`, offset: r(t.square + 0.05), easing: 'cubic-bezier(.3, 0, .6, 1)'},
    {transform: stacked, offset: 1},
  ]
}

export const Shuffle = {
  mounted() {
    this.still = window.matchMedia?.('(prefers-reduced-motion: reduce)')
    this.onVisible = () => this.sync()
    document.addEventListener('visibilitychange', this.onVisible)
    this.cards = [...this.el.querySelectorAll('.shuffle-card')]
    this.animations = []
    this.sync()
  },
  updated() {
    this.cards = [...this.el.querySelectorAll('.shuffle-card')]
    this.stop()
    this.sync()
  },
  destroyed() {
    document.removeEventListener('visibilitychange', this.onVisible)
    this.stop()
  },
  sync() {
    const run = !this.still?.matches && document.visibilityState !== 'hidden' && typeof this.el.animate === 'function'
    if (!run) return this.stop()
    if (this.animations.length) return
    this.animations = this.cards.map((card, i) =>
      card.animate(riffleFrames(i), {duration: RIFFLE.duration, iterations: Infinity, delay: 250}))
  },
  stop() {
    this.animations.forEach(a => a.cancel())
    this.animations = []
  },
}
