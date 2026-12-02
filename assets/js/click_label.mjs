// What a click landed on, as the analytics describe it: the control it
// belongs to (if any), a short selector-ish label, its phx-click and its
// text. Shared by the table's recording (session_recorder.mjs) and the
// lobby's taps (page_signals.mjs).
export const CONTROLS = "button, a, input, select, label, [phx-click], [phx-hook], [role=button]"

export function describeClick(target, controls = CONTROLS) {
  const interactive = target.closest(controls)
  const el = interactive || target
  return {
    interactive,
    el: el.tagName.toLowerCase() + (el.id ? "#" + el.id : "") +
      (el.className && typeof el.className === "string"
        ? "." + el.className.trim().split(/\s+/).slice(0, 2).join(".")
        : ""),
    phx: el.getAttribute("phx-click") || null,
    text: interactive ? (interactive.textContent || "").trim().replace(/\s+/g, " ").slice(0, 40) : null,
  }
}
