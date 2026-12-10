// A button that leaves for Google from a page with no Turbo or Stimulus (the outside layout): disabled on submit
// and saying so, so a slow redirect never looks dead; given back when the page returns from the browser's history.
for (const form of document.querySelectorAll("form[data-opening]")) {
  const button = form.querySelector("button")
  const label = button.textContent
  form.addEventListener("submit", () => setTimeout(() => {
    button.textContent = form.dataset.opening
    button.disabled = true
  }))
  window.addEventListener("pageshow", event => {
    if (!event.persisted) return
    button.textContent = label
    button.disabled = false
  })
}
