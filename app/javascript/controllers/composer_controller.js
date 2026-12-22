import { Controller } from "@hotwired/stimulus"

// Enter sends; Shift+Enter (or Enter while an input method is composing)
// makes a new line. While the agent works, Enter steers it (the Steer button
// shows then). On a touch screen Return only makes a new line, as in Messages,
// and the Send button sends. The box grows with its text. (shadcn: Prompt Input.)
//
// Sending is always what is typed. A built-in command (/new, /stop, …) goes
// through its own form, which Rails rendered with the list; anything else,
// a saved prompt or a skill included, is a message that Rails expands. The
// command list (command_menu_controller) only completes; it never sends.
//
// Up in an empty box brings back the last message sent, as in pi. What is
// typed is kept per conversation in localStorage (draft:<id>) until it is sent.
export default class extends Controller {
  static targets = ["input", "steer"]
  static values = { draftKey: String }

  connect() {
    this.fullPlaceholder = this.inputTarget.placeholder
    this.phone = matchMedia("(max-width: 599px)")
    this.onResize = () => this.updatePlaceholder()
    this.phone.addEventListener("change", this.onResize)
    this.restore()
  }

  disconnect() {
    this.phone?.removeEventListener("change", this.onResize)
  }

  // On connect, and after a refresh morphed the box back to what was rendered.
  restore() {
    this.updatePlaceholder()
    const draft = this.draftKeyValue && readStorage(this.draftKeyValue)
    if (draft && !this.inputTarget.value) this.inputTarget.value = draft
    this.resize()
    this.correct()
  }

  updatePlaceholder() {
    // A phone has room for "Message" and not the agent's name after it.
    this.inputTarget.placeholder = this.phone?.matches ? "Message" : this.fullPlaceholder
  }

  // A phone's keyboard capitalises and corrects a sentence, as in Messages,
  // but not a slash command, whose name must stay as typed (#71).
  correct() {
    const command = this.inputTarget.value.startsWith("/")
    this.inputTarget.setAttribute("autocorrect", command ? "off" : "on")
    this.inputTarget.setAttribute("autocapitalize", command ? "off" : "sentences")
  }

  submitOnEnter(event) {
    if (event.key !== "Enter" || event.shiftKey || event.isComposing || matchMedia("(pointer: coarse)").matches) return
    event.preventDefault()
    // Once: a message on its way is not sent again by a second Enter.
    if (this.empty || this.element.hasAttribute("aria-busy")) return
    this.element.requestSubmit(this.hasSteerTarget && this.steerTarget.checkVisibility() ? this.steerTarget : null)
  }

  // Words, pictures or both; not nothing. A built-in command never goes as a
  // message, whichever way it was sent (Enter or the Send button).
  send(event) {
    if (this.empty || this.runCommand()) return event.preventDefault()
    this.lastSent = this.inputTarget.value.trim()
  }

  recall(event) {
    const box = this.inputTarget
    if (event.key !== "ArrowUp" || event.defaultPrevented || box.value || box.selectionStart !== 0) return
    const text = this.lastSent ?? lastMessage()
    if (!text) return
    event.preventDefault()
    fill(box, text)
    box.setSelectionRange(text.length, text.length)
  }

  keepDraft() {
    if (!this.draftKeyValue) return
    const text = this.inputTarget.value
    writeStorage(this.draftKeyValue, text.trim() ? text : null)
  }

  get empty() {
    return !this.inputTarget.value.trim() && ![ ...this.element.querySelectorAll("input[type=file]") ].some(input => input.files.length)
  }

  resize() {
    this.inputTarget.style.height = "auto"
    this.inputTarget.style.height = `${Math.min(this.inputTarget.scrollHeight, 240)}px`
  }

  // Runs the built-in the text names, and says whether there was one.
  runCommand() {
    const [ , name, rest ] = this.inputTarget.value.trim().match(/^\/(\S+)(?:\s+([\s\S]*))?$/) ?? []
    const command = name && this.element.querySelector(`[role=option][data-kind=command][data-name="${CSS.escape(name)}"]`)
    if (!command) return false
    const argument = (rest ?? "").trim()
    // A command that takes a name from the list (/model, /thinking) takes one
    // line; what follows stays in the box rather than going as the name.
    const named = this.element.querySelector(`[role=option][data-kind=argument][data-command="${CSS.escape(name)}"]`)
    if (named && argument.includes("\n")) {
      say(this.element, `/${name} takes one line. Send the rest as its own message.`)
      return true
    }
    const problem = command.dataset.run ? this.run(command.dataset.run) : this.submitCommand(command, argument)
    say(this.element, problem ?? "")
    if (!problem) {
      this.lastSent = this.inputTarget.value.trim()
      fill(this.inputTarget, "")
    }
    return true
  }

  // Fills in the command's form and sends it; a reason when it cannot.
  submitCommand(command, argument) {
    if (command.dataset.missing && !argument) return command.dataset.missing
    const form = document.getElementById(command.dataset.form)
    const field = form.querySelector("[data-command-argument]")
    if (field) field.value = argument
    form.requestSubmit()
  }

  run(action) {
    if (action === "help") {
      const dialog = document.getElementById("help_dialog")
      if (dialog && !dialog.open) dialog.showModal()
    } else if (action === "copy") {
      const buttons = document.querySelectorAll("#messages [data-copy-reply]")
      if (!buttons.length) return "There is no reply to copy yet."
      buttons[buttons.length - 1].click()
    }
  }
}

// Why a message did not go, said in one place under the box.
export const say = (form, ...parts) => {
  const error = form.querySelector("#composer_error")
  if (error) error.replaceChildren(...parts.filter(Boolean))
}

// As typing would: the box grows, keeps its draft and the commands follow.
export const fill = (box, text) => {
  box.value = text
  box.dispatchEvent(new Event("input", { bubbles: true }))
}

// The person's newest message on the page, as they typed it.
const lastMessage = () => {
  const messages = document.querySelectorAll("#messages > [data-role=user]")
  const message = messages[messages.length - 1]
  return message?.dataset.typed ?? message?.querySelector(".ui-bubble__text")?.textContent.trim()
}

const readStorage = key => { try { return localStorage.getItem(key) } catch { return null } }
const writeStorage = (key, value) => {
  try { value === null ? localStorage.removeItem(key) : localStorage.setItem(key, value) } catch {}
}
