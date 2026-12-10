import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"
import { fileChip } from "controllers/attachments_controller"

// Echo a send while it is in flight. Restore the draft only on refusal.
export default class extends Controller {
  static targets = ["message", "working"]

  connect() {
    this.messages = this.element.querySelector("#messages")
    this.observer = new MutationObserver(() => this.retire())
    this.observer.observe(this.messages, { childList: true })
    const queued = this.element.querySelector(".chat__queued")
    if (queued) this.observer.observe(queued, { childList: true })
  }

  disconnect() {
    this.observer.disconnect()
  }

  show({ target: form, detail: { formSubmission } }) {
    if (form.matches("[data-recall]")) return this.recall(form)
    if (!form.matches("[data-echo]")) return
    const field = form.querySelector("[name=content]")
    const text = field?.value.trim() ?? ""
    const body = formSubmission?.body instanceof FormData ? formSubmission.body : null
    const id = form.id === "composer" && body?.get("request_id")
    const author = form.dataset.authorId
    const thread = this.messages.dataset.conversationId
    const sent = name => body?.getAll(name).filter(file => file instanceof File && file.size) ?? []
    const pictures = sent("images[]")
    const files = sent("files[]")
    if (!text && !pictures.length && !files.length) return

    const echo = this.messageTarget.content.firstElementChild.cloneNode(true)
    echo.querySelector(".ui-bubble__text").textContent = text
    if (!text) echo.querySelector(".ui-bubble").remove()
    if (files.length) echo.prepend(chips(files))
    if (pictures.length) echo.prepend(previews(pictures))
    // Committed copies of these words already on the page are not this one's.
    // A saved prompt or a skill comes back as other words (Rails expanded it),
    // so its echo goes with the next message of the person's to arrive.
    if (expands(form, text)) {
      echo.dataset.expands = ""
      echo.dataset.seen = this.sent()
    } else {
      echo.dataset.seen = this.sent(text)
    }
    this.messages.querySelector(".chat__empty:not([data-connect])")?.remove()
    this.messages.append(echo)

    const live = this.element.querySelector(".chat__live")
    const working = live && this.hasWorkingTarget && !live.querySelector(".ui-message") ? this.workingTarget.content.firstElementChild.cloneNode(true) : null
    if (working) live.append(working)

    const typed = field.tagName === "TEXTAREA"
    // The input event lets the box shrink and grow with the words it holds.
    if (typed) refill(field, "")
    const keepPage = e => {
      const r = e.detail.fetchResponse
      if (r.isHTML && (r.serverError || r.statusCode === 499)) e.preventDefault()
    }
    const beforeResponse = "turbo:before-fetch-response"
    form.addEventListener(beforeResponse, keepPage)
    form.addEventListener("turbo:submit-end", ({ detail: { success, fetchResponse: r } }) => {
      form.removeEventListener(beforeResponse, keepPage)
      if (success) return
      working?.remove()
      if (r instanceof Turbo.FetchResponse && r.clientError && r.statusCode < 499) {
        discard(echo)
        if (typed && !field.value) refill(field, text)
        return
      }
      if (id && author) {
        this.recover = () => {
          const input = this.element.querySelector("#composer_request_id")
          if (input?.value !== id || input.form?.dataset.authorId !== author || this.messages.dataset.conversationId !== thread) return
          if (![...this.messages.querySelectorAll(committed)].some(({ dataset }) => dataset.requestId === id && dataset.authorId === author)) return
          input.value = crypto.randomUUID()
          this.recover = null
        }
        this.recover()
      }
      if (echo.isConnected) echo.insertAdjacentHTML("beforeend", '<span class="message__usage" role="status">Not confirmed yet</span>')
    }, { once: true })
  }

  // Heard on the form: its list is redrawn before the answer.
  recall(form) {
    const field = this.element.querySelector("form[data-echo] [name=content]")
    form.addEventListener("turbo:submit-end", ({ detail }) => {
      if (!detail.success || !field) return
      refill(field, [ form.dataset.recall, field.value ].filter(Boolean).join("\n\n"))
      field.focus()
    }, { once: true })
  }

  // One committed copy retires one echo of the same words, oldest first.
  retire() {
    this.recover?.()
    const echoes = [ ...this.messages.querySelectorAll(":scope > [data-pending]") ]
    for (const echo of echoes) {
      const expanded = "expands" in echo.dataset
      if (!echo.isConnected || this.sent(expanded ? undefined : words(echo)) <= Number(echo.dataset.seen)) continue
      discard(echo)
      for (const other of echoes) {
        if (other.isConnected && ("expands" in other.dataset) === expanded && (expanded || words(other) === words(echo))) {
          other.dataset.seen = Number(other.dataset.seen) + 1
        }
      }
    }
  }

  // The person's messages on the page, committed or queued: those with these words, or all.
  sent(text) {
    const waiting = this.element.querySelectorAll(".chat__queued > [data-role=user]")
    return [ ...this.messages.querySelectorAll(committed), ...waiting ]
      .filter(message => text === undefined || words(message) === squish(text)).length
  }
}

const committed = ":scope > [data-role=user]:not([data-pending])"

const refill = (field, value) => {
  field.value = value
  field.dispatchEvent(new Event("input", { bubbles: true }))
}
// "/review this" when the agent has a saved prompt called review, or "/skill:x".
const expands = (form, text) => {
  const name = text.match(/^\/(\S+)/)?.[1]
  return Boolean(name && form.querySelector(`[role=option]:is([data-kind=prompt], [data-kind=skill])[data-name="${CSS.escape(name)}"]`))
}
const squish = text => text.replace(/\s+/g, " ").trim()
// The words of a person's message, not its buttons or pictures.
const words = element => squish(element.querySelector(".ui-bubble__text")?.textContent ?? "")

const previews = files => {
  const list = document.createElement("div")
  list.className = "ui-images"
  for (const file of files) {
    // As the sent message will show it (ui/_images): a link to the full size.
    const link = document.createElement("a")
    link.className = "ui-images__link"
    link.href = URL.createObjectURL(file)
    link.target = "_blank"
    const image = document.createElement("img")
    image.className = "ui-images__image"
    image.src = link.href
    image.alt = "Picture you sent"
    link.append(image)
    list.append(link)
  }
  return list
}

const chips = files => {
  const list = document.createElement("div")
  list.className = "ui-files"
  list.append(...files.map(fileChip))
  return list
}

const discard = echo => {
  echo.querySelectorAll("img[src^='blob:']").forEach(image => URL.revokeObjectURL(image.src))
  echo.remove()
}
