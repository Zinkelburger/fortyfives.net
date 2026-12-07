// The "Why ..." row under a play-along's button on the rules page
// (PlayAlongComponents.reasons/1). When it is opened, the page moves just
// far enough to bring its points into view; if they already are, or the row
// is being closed, nothing moves.

const open = el => el.querySelector('[aria-expanded]')?.getAttribute('aria-expanded') === 'true'

export const PlayReasons = {
  beforeUpdate() {
    this.was = open(this.el)
  },

  // The page's own scroll-behavior decides whether it glides or jumps
  // (it jumps for a reader who asked for less motion).
  updated() {
    if (!this.was && open(this.el)) this.el.scrollIntoView({block: 'nearest'})
  },
}
