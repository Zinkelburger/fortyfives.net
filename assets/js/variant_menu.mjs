// A private table's menu of games. While it has the focus LiveView leaves its
// value alone, so the server says which game the table plays now: another
// player chose, or this choice was not taken.
//
// On Windows and Linux an arrow key on the closed menu chooses each game it
// passes, and a game just big enough for those seated starts at once. So a
// key does not start one (`data-starts`): Enter does, and leaving the menu
// puts it back to the game the table plays. A game picked from the open menu
// is chosen as ever.
const CHOOSES = ['Enter', ' ', 'Tab']

export const VariantMenu = {
  mounted() {
    this.key = false
    this.held = null
    this.onKeyDown = event => {
      this.key = !CHOOSES.includes(event.key)
      if (event.key !== 'Enter' || !this.held) return
      event.preventDefault()
      this.held = null
      this.el.dispatchEvent(new Event('change', {bubbles: true}))
    }
    this.onKeyUp = () => { this.key = false }
    // `input`, then `change`: LiveView sends on either.
    this.onChoice = event => {
      const starts = this.el.selectedOptions[0]?.dataset.starts === 'true'
      this.held = this.key && starts ? this.el.value : null
      if (this.held) event.stopPropagation()
    }
    // LiveView takes the focus away and gives it back around a patch.
    this.onBlur = () => setTimeout(() => {
      if (!this.held || this.el.ownerDocument.activeElement === this.el) return
      this.held = null
      this.el.value = this.el.dataset.plays
    })
    this.el.addEventListener('keydown', this.onKeyDown)
    this.el.addEventListener('keyup', this.onKeyUp)
    this.el.addEventListener('input', this.onChoice)
    this.el.addEventListener('change', this.onChoice)
    this.el.addEventListener('blur', this.onBlur)
    this.handleEvent('variant', ({id}) => { this.el.value = this.held || id })
  },
  // The page's answer to a game passed on the way does not undo the one held.
  updated() {
    if (this.held) this.el.value = this.held
  },
}
