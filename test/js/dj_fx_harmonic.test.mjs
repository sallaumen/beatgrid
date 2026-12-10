import test from "node:test"
import assert from "node:assert/strict"
import { harmonicLayer } from "../../assets/js/dj/fx_harmonic.js"

const sampleRate = 22050, length = sampleRate * 2
const tau = 2*Math.PI
const layer = (channels) => harmonicLayer({sampleRate,channels})
const energy = (samples,hz) => {
  let a=0,b=0
  for (let i=sampleRate/4|0;i<samples.length-sampleRate/4;i++) {a+=samples[i]*Math.cos(tau*hz*i/sampleRate);b+=samples[i]*Math.sin(tau*hz*i/sampleRate)}
  return Math.hypot(a,b)/(samples.length-sampleRate/2)
}
test("Foco follows a tonal line at its original time and suppresses percussion",()=>{
  const tone = Float32Array.from({length},(_,i)=>.17*Math.sin(tau*440*i/sampleRate) + .06*Math.sin(tau*880*i/sampleRate))
  let seed=1
  const noise=()=>{seed=(Math.imul(seed,1664525)+1013904223)>>>0;return seed/2**32-.5}
  const mixed=tone.map((x,i)=>x+(i%(sampleRate/2|0)<200?.45*noise():0))
  const result=layer([mixed])
  assert.ok(result)
  const [out]=result.channels
  assert.equal(out.length,length)
  assert.ok(energy(out,440)>.035 && energy(out,880)>.012)
  assert.ok(energy(out,440)>energy(out,1300)*10)
  const err=out.reduce((n,x,i)=>n+x*tone[i],0)
  assert.ok(err>0, "the tonal layer is phase coherent rather than delayed")
})
test("Foco refuses silence and diffuse noise instead of boosting it",()=>{
  let seed=1
  const noise=Float32Array.from({length},()=>{seed=(Math.imul(seed,1664525)+1013904223)>>>0;return (seed/2**32-.5)*.4})
  assert.equal(layer([new Float32Array(length)]),null)
  assert.equal(layer([noise]),null)
})

test("Oitava raises only the prepared tonal layer by one octave, with the same duration",()=>{
  const left=Float32Array.from({length},(_,i)=>.15*Math.sin(tau*440*i/sampleRate)+.05*Math.sin(tau*70*i/sampleRate))
  const right=Float32Array.from({length},(_,i)=>.13*Math.sin(tau*440*i/sampleRate)+.05*Math.sin(tau*70*i/sampleRate))
  const result=harmonicLayer({sampleRate,channels:[left,right],mode:"oitava"})
  assert.ok(result)
  assert.equal(result.channels.length,1,"a mono-compatible octave layer")
  const [out]=result.channels
  assert.equal(out.length,length)
  assert.ok(energy(out,880)>.035 && energy(out,880)>energy(out,440)*20)
  assert.ok(energy(out,880)>energy(out,140)*20)
})
