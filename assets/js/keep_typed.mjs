// Text typed before the page is connected stays typed.
//
// The server draws a page twice: once as plain HTML and again when its live
// connection joins. The second drawing knows nothing of what was typed in
// between, and LiveView spares only the field with the focus, so on a slow
// connection the username went blank while its owner typed the email. The
// same goes for a page joining again after its connection dropped.

const TYPED_IN = new Set(['text', 'email', 'password', 'search', 'tel', 'url', 'number', 'textarea'])

// LiveView's `onBeforeElUpdated`: `from` is on the page, `to` is about to
// replace it. A field nobody touched still has the value it was drawn with
// (`defaultValue`) and takes the server's.
export function keepTyped(from, to) {
  if (!TYPED_IN.has(from.type) || from.value === from.defaultValue) return
  const view = from.closest('[data-phx-session]')
  if (view && !view.classList.contains('phx-connected')) to.value = from.value
}
