// The little of the DOM the booth's views touch, with attributes, focus and sizes that a
// test can set. Selectors: "[data-x]" and "[data-x=y]".
export class El extends EventTarget {
  constructor(doc, attrs = {}, children = []) {
    super()
    this.ownerDocument = doc
    this.attrs = {}
    this.dataset = {}
    this.children = []
    this.parent = null
    this.hidden = false
    this.textContent = ""
    this.offsetWidth = 0
    this.clientWidth = 0
    const props = {}
    this.style = {transform: "", width: "", setProperty: (k, v) => { props[k] = v }, getPropertyValue: k => props[k] ?? ""}
    for (const [name, value] of Object.entries(attrs)) this.setAttribute(name, value)
    this.append(...children)
  }
  getAttribute(name) { return this.attrs[name] ?? null }
  setAttribute(name, value) {
    this.attrs[name] = String(value)
    if (name.startsWith("data-")) this.dataset[name.slice(5).replace(/-(\w)/g, (_, c) => c.toUpperCase())] = String(value)
  }
  append(...els) {
    for (const el of els) {
      el.parent = this
      this.children.push(el)
    }
  }
  getBoundingClientRect() { return {width: this.clientWidth || this.offsetWidth} }
  get parentNode() { return this.parent }
  remove() {
    if (this.parent) this.parent.children = this.parent.children.filter(el => el !== this)
    this.parent = null
    if (this.ownerDocument.activeElement === this) this.ownerDocument.activeElement = this.ownerDocument.body
  }
  focus() { this.ownerDocument.activeElement = this }
  click() { this.dispatchEvent(new Event("click")) }
  querySelectorAll(selector) {
    const [name, value] = selector.slice(1, -1).split("=")
    const hit = el => el.attrs[name] !== undefined && (value === undefined || el.attrs[name] === value)
    return this.children.flatMap(el => [...(hit(el) ? [el] : []), ...el.querySelectorAll(selector)])
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0] || null }
}

export function fakeDocument({chipWidth = 130} = {}) {
  const ids = {}
  const doc = {
    body: null, activeElement: null, ids,
    getElementById: id => ids[id] || null,
    createElement: () => Object.assign(new El(doc), {offsetWidth: chipWidth}),
    add: (id, attrs = {}, children = []) => (ids[id] = new El(doc, attrs, children)),
    el: (attrs = {}, children = []) => new El(doc, attrs, children),
  }
  doc.body = new El(doc)
  doc.activeElement = doc.body
  return doc
}
