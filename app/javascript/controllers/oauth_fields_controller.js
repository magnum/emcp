import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static values = { source: String }

  copy() {
    const source = document.querySelector(this.sourceValue)
    if (!source) return

    source.querySelectorAll("input, select, textarea").forEach((field) => {
      if (!field.name || field.disabled) return
      if (field.name === "authenticity_token" || field.name === "commit" || field.name === "_method") return
      if ((field.type === "checkbox" || field.type === "radio") && !field.checked) return

      let hidden = this.element.querySelector(`input[type="hidden"][name="${CSS.escape(field.name)}"]`)
      if (!hidden) {
        hidden = document.createElement("input")
        hidden.type = "hidden"
        hidden.name = field.name
        this.element.appendChild(hidden)
      }
      hidden.value = field.value
    })
  }
}
