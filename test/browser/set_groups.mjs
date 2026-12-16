// Two linked copies of one set. The same file must play in both, without room output.
import assert from "node:assert/strict"
import {createRequire} from "node:module"
import {muteSpeakers} from "./mute_speakers.mjs"
import {watchPage} from "./diagnostics.mjs"

const require = createRequire(import.meta.url)
const {webkit} = require(process.env.PLAYWRIGHT_MODULE || "playwright")
const {BEATGRID_FIXTURE_URL: base, BEATGRID_GROUP: group, BEATGRID_DEMO: demo,
  BEATGRID_FIRST_TRACK: first, BEATGRID_SHOT_DIR: shots} = process.env
assert.ok(base && group && demo && first)
const browser = await webkit.launch()
const page = await browser.newPage({viewport:{width:1280,height:720}})
const diagnose = watchPage(page)
const errors = []
page.on("pageerror",error => errors.push(error.message))
page.setDefaultTimeout(12000)
await page.addInitScript(muteSpeakers)
await page.route(/^https?:/,route => new URL(route.request().url()).origin === new URL(base).origin ? route.continue() : route.abort())
const connected = () => page.locator("[data-phx-main].phx-connected").waitFor()
const shot = name => shots && page.screenshot({path: shots + "/" + name + ".png"})
const playing = id => page.waitForFunction(id => {
  const snap = window.__djEngine.snapshot()
  return ["a","b"].some(d => {
    const el = document.getElementById("dj-audio-" + d)
    return snap[d].trackId === id && !el.paused && el.currentTime > 0.35
  })
},id,{timeout:25000,polling:100})
try {
  await page.goto(base+"/grupos/"+demo)
  await connected()
  assert.match(await page.locator("#group-summary").innerText(),/5:00:00/)
  const blocks = page.locator("#group-blocks li")
  assert.equal(await blocks.count(),5)
  const order = () => blocks.evaluateAll(rows => rows.map(el=>el.id))
  const original = await order()
  await page.locator("#prepare-session").focus()
  assert.notEqual(await page.locator("#prepare-session").evaluate(el=>getComputedStyle(el).outlineStyle),"none")
  await shot("plan")
  await blocks.nth(0).locator("[data-grip]").dragTo(blocks.nth(2))
  await page.waitForFunction(id => document.querySelector("#group-blocks li:nth-child(3)").id === id,original[0])
  await blocks.nth(2).getByRole("button",{name:/Subir/}).press("Enter")
  await page.waitForFunction(id => document.querySelector("#group-blocks li:nth-child(2)").id === id,original[0])
  await blocks.nth(1).getByRole("button",{name:/Subir/}).press("Enter")
  await page.waitForFunction(id => document.querySelector("#group-blocks li:first-child").id === id,original[0])
  assert.deepEqual(await order(),original)
  await blocks.nth(2).locator("a").click()
  await page.waitForURL(/bloco=/)
  await page.reload()
  await connected()
  assert.match(await page.locator("[id^=detail-] h2").innerText(),/roots/)
  await page.locator("#group-source").click()
  await page.locator("#set-groups").click()
  await page.locator("#group-source").waitFor()
  for(const width of [390,1280,1440]){
    await page.setViewportSize({width,height:width===390?844:800})
    await shot("plan-"+width)
    const metrics = await page.evaluate(()=>[document.documentElement.scrollWidth,innerWidth,document.querySelector("#prepare-session").getBoundingClientRect().bottom,innerHeight])
    console.log("Layout",metrics)
    assert.ok(metrics[0]<=metrics[1]+1 && metrics[2]<=metrics[3])
  }
  await page.locator("#unknown-styles").click()
  const missing = page.locator("form[id^='style-']")
  await page.waitForFunction(()=>document.querySelectorAll("form[id^='style-']").length === 5)
  await missing.first().locator("input[name=style]").fill("Nova MPB")
  await missing.first().locator("button").click()
  await page.waitForFunction(()=>document.querySelectorAll("form[id^='style-']").length === 4)
  await page.goto(base+"/grupos/"+group)
  await connected()
  await page.locator("#prepare-session").click()
  await page.locator("#dj-source-focus").click()
  await page.locator("#session-origin").waitFor()
  await page.waitForFunction(()=>window.__djEngine)
  const rows = page.locator("#dj-queue-list [data-dj-entry]")
  const keys = () => rows.evaluateAll(list=>list.map(row=>row.dataset.trackId))
  const [a,b,c,d] = await keys()
  assert.ok(a.startsWith(first) && c.startsWith(first) && a!==c)
  for (const key of [a,c]) {
    await page.locator("#dj-library-track-"+first+" [aria-controls='dj-queue-track-"+key+"']").waitFor()
  }
  await shot("booth")
  await page.getByRole("button",{name:"Tocar set do início"}).click()
  await playing(a)
  await page.evaluate(()=>window.__djEngine.decks.a.seek(10))
  await playing(b)
  await page.evaluate(()=>window.__djEngine.decks.b.seek(10))
  await playing(c)
  await page.locator("#dj-queue-track-"+c+"[aria-current=step]").waitFor()
  await shot("repeat")
  await page.reload()
  await connected()
  if (!(await rows.nth(2).isVisible())) await page.locator("#dj-source-focus").click()
  await rows.nth(2).locator(".dj-source-identity a").focus()
  await page.keyboard.press("Alt+ArrowDown")
  await page.waitForFunction(key=>document.querySelector("#dj-queue-list li:last-child").dataset.trackId === key,c)
  await page.reload()
  await connected()
  assert.deepEqual(await keys(),[a,b,d,c])
  assert.deepEqual(errors,[])
  console.log("Group plan, drag, keyboard, return, muted media A → B → A, queue reload passed")
} catch(error) {
  console.error(diagnose())
  await shot("failure")
  throw error
} finally {
  await browser.close()
}
