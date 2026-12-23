import { Controller } from "@hotwired/stimulus"

// The sign-up card (sign_ups/edit). The browser checks what it can before the card is sent; its refusal goes under the
// field, in the words Rails would say (data-refusal), rather than in the browser's bubble, unfolding what hides the
// field. The first refused has the focus. Her first email says her name as it is typed.
export default class extends Controller {
  static targets = [ "name" ]

  name({ target }) {
    this.nameTarget.textContent = target.value.trim()
  }

  refuse(event) {
    const field = event.target
    event.preventDefault()
    field.closest("details")?.setAttribute("open", "")
    this.say(field, field.dataset.refusal || field.validationMessage)
    if (field === [ ...this.element.elements ].find(each => each.willValidate && !each.validity.valid)) field.focus()
  }

  accept({ target }) {
    if (target.ariaInvalid && target.validity.valid) this.say(target, "")
  }

  say(field, words) {
    field.ariaInvalid = words ? "true" : null
    document.getElementById(`${field.id}_error`).textContent = words
  }
}
