import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  connect() {
    this.stopped = false
    this.queue = Array.from(this.element.querySelectorAll("[data-service-check-needed] form"))
    this.runNext()
  }

  disconnect() {
    this.stopped = true
    this.queue = []
  }

  runNext() {
    if (this.stopped) return

    const form = this.queue.shift()
    if (!form?.isConnected) {
      if (this.queue.length > 0) this.runNext()
      return
    }

    let finished = false
    const finish = () => {
      if (finished) return

      finished = true
      form.removeEventListener("turbo:submit-end", finish)
      window.clearTimeout(this.timer)
      this.runNext()
    }

    form.addEventListener("turbo:submit-end", finish)
    this.timer = window.setTimeout(finish, 25000)
    form.requestSubmit()
  }
}
