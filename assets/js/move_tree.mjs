// The analysis board's move list (AnalysisComponents.move_list): keeps the
// current move in view, and opens the move menu ("analysis_live.ex", event
// "menu") on a right-click, or a long press on a touch screen.

export const LONG_PRESS_MS = 500
// A finger that moves further than this is scrolling, not pressing.
const SLOP_PX = 10

export const MoveTree = {
  mounted() {
    this.timer = null
    this.pressed = false

    this.onContext = event => {
      const move = this.moveAt(event.target)
      if (!move) return
      event.preventDefault()
      this.cancel()
      this.open(move, event.clientX, event.clientY)
    }

    this.onDown = event => {
      if (event.pointerType === 'mouse') return
      const move = this.moveAt(event.target)
      if (!move) return
      this.start = {x: event.clientX, y: event.clientY}
      this.cancel()
      this.timer = setTimeout(() => {
        this.timer = null
        this.pressed = true
        this.open(move, this.start.x, this.start.y)
      }, LONG_PRESS_MS)
    }

    this.onMove = event => {
      if (!this.timer) return
      if (Math.hypot(event.clientX - this.start.x, event.clientY - this.start.y) > SLOP_PX) this.cancel()
    }

    this.onUp = () => this.cancel()

    // The tap that ends a long press opens the menu, not the move.
    this.onClick = event => {
      if (!this.pressed) return
      this.pressed = false
      event.preventDefault()
      event.stopPropagation()
    }

    this.el.addEventListener('contextmenu', this.onContext)
    this.el.addEventListener('pointerdown', this.onDown)
    this.el.addEventListener('pointermove', this.onMove)
    this.el.addEventListener('pointerup', this.onUp)
    this.el.addEventListener('pointercancel', this.onUp)
    this.el.addEventListener('click', this.onClick, true)
    this.scroll()
  },

  updated() { this.scroll() },

  destroyed() { this.cancel() },

  moveAt(target) {
    const move = target && target.closest && target.closest('[data-node]')
    return move && this.el.contains(move) ? move : null
  },

  cancel() {
    if (this.timer) clearTimeout(this.timer)
    this.timer = null
  },

  open(move, x, y) {
    this.pushEvent('menu', {id: move.dataset.node, x: String(Math.round(x)), y: String(Math.round(y))})
  },

  // The current move stays inside the scrolling list.
  scroll() {
    const current = this.el.querySelector('.move-current')
    if (!current) { this.el.scrollTop = this.el.scrollHeight; return }
    const list = this.el.getBoundingClientRect()
    const box = current.getBoundingClientRect()
    if (box.top < list.top || box.bottom > list.bottom)
      this.el.scrollTop += box.top - list.top - this.el.clientHeight / 2
  },
}

// A menu opened where the pointer was moves back inside the window.
export const KeepInView = {
  mounted() { this.fit() },
  updated() { this.fit() },
  fit() {
    const margin = 8
    const box = this.el.getBoundingClientRect()
    const left = Math.max(margin, Math.min(box.left, window.innerWidth - box.width - margin))
    const top = Math.max(margin, Math.min(box.top, window.innerHeight - box.height - margin))
    this.el.style.left = `${left}px`
    this.el.style.top = `${top}px`
  },
}
