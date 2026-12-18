// Self-contained so the exact DSP can run in a local, short-lived Worker.
// Centered overlap-add preserves the recording's time and phase. A horizontal
// median rewards sustained tonal ridges; the vertical median suppresses drums.
export function harmonicLayer({channels, sampleRate, mode="foco"}) {
  if (![1,2].includes(channels?.length) || !(sampleRate >= 16000) || sampleRate > 48000) return null
  const length = channels[0].length
  if (length < sampleRate / 2 || length > sampleRate * 12 || channels.some(x => x.length !== length)) return null
  const octave = mode === "oitava", stretch=octave?2:1
  const size = sampleRate <= 24000 ? 1024 : 2048, hop = size / 4, bins = size/2 + 1
  const frames = Math.ceil(length/hop)+1, tau = 2*Math.PI
  const window = Float64Array.from({length:size}, (_,i)=>.5-.5*Math.cos(tau*i/size))
  const cos = Float64Array.from({length:size/2}, (_,i)=>Math.cos(tau*i/size))
  const sin = Float64Array.from({length:size/2}, (_,i)=>Math.sin(tau*i/size))
  const rev = Uint16Array.from({length:size},(_,i)=>{
    let n=i,j=0
    for(let bit=size;bit>1;bit>>=1){j=(j<<1)|(n&1);n>>=1}
    return j
  })
  const re=new Float64Array(size),im=new Float64Array(size)
  function fft(back=false){
    for(let width=2;width<=size;width*=2){
      const step=size/width,half=width/2
      for(let start=0;start<size;start+=width){
        for(let k=0;k<half;k++){
          const a=start+k,b=a+half,p=k*step, s=sin[p]*(back?1:-1)
          const r=re[b]*cos[p]-im[b]*s, m=re[b]*s+im[b]*cos[p]
          re[b]=re[a]-r;im[b]=im[a]-m
          re[a]+=r;im[a]+=m
        }
      }
    }
  }
  function median(values) {
    values.sort()
    return values[values.length>>1]
  }
  let sourcePower=0, sourcePeak=0, layerPower=0, layerPeak=0, tonalPower=0, bandPower=0
  for (const channel of channels) for(const v of channel){sourcePower+=v*v; sourcePeak=Math.max(sourcePeak,Math.abs(v))}
  if(sourcePeak >= .80 || sourcePower < 1e-6) return null
  if(octave)sourcePower/=channels.length
  const tonalChannels=octave && channels.length===2?[channels[0].map((v,i)=>(v+channels[1][i])/2)]:channels
  const low=octave?325:380, high=octave?1950:3100
  const first=Math.max(1,Math.floor(low*size/sampleRate)),last=Math.min(bins-2,Math.ceil(high*size/sampleRate))
  const outputs=[]
  for(const channel of tonalChannels){
    const real=[],imag=[],magnitudes=[]
    for(let f=0;f<frames;f++){
      const offset=f*hop-size/2
      im.fill(0)
      for(let i=0;i<size;i++)re[rev[i]]=(channel[offset+i]??0)*window[i]
      fft()
      real.push(Float32Array.from(re.subarray(0,bins)))
      imag.push(Float32Array.from(im.subarray(0,bins)))
      magnitudes.push(Float32Array.from({length:bins},(_,k)=>Math.hypot(re[k],im[k])))
    }
    const output=new Float32Array(length*stretch), norm=new Float32Array(length*stretch)
    const previousPhase=new Float64Array(bins), synthesisPhase=new Float64Array(bins)
    const across=new Float32Array(17),vertical=new Float32Array(17)
    for(let f=0;f<frames;f++){
      re.fill(0);im.fill(0)
      for(let k=first;k<=last;k++){
        for(let v=-8;v<=8;v++){
          across[v+8]=magnitudes[Math.max(0,Math.min(frames-1,f+v))][k]
          vertical[v+8]=magnitudes[f][Math.max(0,Math.min(bins-1,k+v))]
        }
        const h=median(across),p=median(vertical),mask=h*h/(h*h+1.65*p*p+1e-12)
        const original=magnitudes[f][k]**2
        bandPower+=original
        if(mask>.70)tonalPower+=original
        const hz=k*sampleRate/size
        const edge=Math.max(0,Math.min(1,(hz-low)/80,(high-hz)/220))
        const gain=mask*edge
        if(octave){
          const phase=Math.atan2(imag[f][k],real[f][k]), expected=tau*k*hop/size
          const deviation=phase-previousPhase[k]-expected
          const wrapped=deviation-tau*Math.round(deviation/tau)
          synthesisPhase[k]=f===0?phase:synthesisPhase[k]+stretch*(expected+wrapped)
          previousPhase[k]=phase
          const magnitude=magnitudes[f][k]*gain
          re[rev[k]]=magnitude*Math.cos(synthesisPhase[k]);im[rev[k]]=magnitude*Math.sin(synthesisPhase[k])
        }else{
          re[rev[k]]=real[f][k]*gain;im[rev[k]]=imag[f][k]*gain
        }
        re[rev[size-k]]=re[rev[k]];im[rev[size-k]]=-im[rev[k]]
      }
      fft(true)
      const offset=f*hop*stretch-size/2
      for(let i=0;i<size;i++){
        const j=i+offset
        if(j<0||j>=output.length)continue
        output[j]+=re[i]/size*window[i];norm[j]+=window[i]**2
      }
    }
    // The stretched, band-limited tonal estimate is read at twice its
    // speed: every note moves by exactly an octave, but its timestamp does not.
    const result=octave?new Float32Array(length):output
    for(let i=0;i<length;i++){
      const j=i*stretch
      result[i]=output[j]/Math.max(norm[j],1e-6)
      layerPower+=result[i]**2; layerPeak=Math.max(layerPeak,Math.abs(result[i]))
    }
    outputs.push(result)
  }
  if(tonalPower < bandPower*.28 || layerPower < sourcePower*.008 || layerPeak < .001)return null
  const gain=Math.min((octave?.78:.47)*Math.sqrt(sourcePower/layerPower),(.95-sourcePeak)/layerPeak,3)
  if(gain<.12)return null
  for(const output of outputs)for(let i=0;i<output.length;i++) output[i]*=gain
  return {channels:outputs,sampleRate,gain,tonalRatio:tonalPower/bandPower}
}

// One worker at a time for both decks. The original AudioBuffer is never
// transferred; only a bounded private slice travels to the worker. A completed
// cache entry revises the plan; unresolved/declined windows are never offered.
const prepared = new WeakMap()
const queue = []
const blocked = new Set()
let active = false
function preparation(audio) {
  let state = prepared.get(audio)
  if (!state) {
    state = {revision: 0, entries: new Map()}
    prepared.set(audio,state)
  }
  return state
}
export function harmonicRateSafe(deck) {
  return deck.vinylMode || Math.abs((deck.playbackRate || 1) - 1) < .0001
}
export function harmonicRevision(audio) {
  return audio ? prepared.get(audio)?.revision ?? 0 : 0
}
// A preview must not occupy the worker queue or evict a future live window.
export function preparedHarmonic(audio, fromMs, toMs, mode = "foco") {
  return prepared.get(audio)?.entries.get(`${mode}:${fromMs}:${toMs}`)
}

export function prepareHarmonic(audio, fromMs, toMs, mode="foco") {
  if (!audio || typeof Worker === "undefined" || ![1,2].includes(audio.numberOfChannels) ||
      audio.sampleRate < 16000 || !(toMs > fromMs) || toMs-fromMs > 12000) return null
  const key = `${mode}:${fromMs}:${toMs}`, state=preparation(audio)
  if (state.entries.has(key)) return state.entries.get(key)
  // The cap bounds the rendered layers a record holds (or has on their way). A declined
  // window holds only its answer, which stops a second worker run: it takes no slot.
  if ([...state.entries].filter(([k,held])=>k.startsWith(mode+":") && held.status!=="declined").length >= 12) return null
  if (queue.length >= 4) {
    // A new record may have no work of its own to invalidate its cached plan.
    // Wake that plan when a slot opens, without queuing stale audio or windows.
    if (![...state.entries.values()].some(entry => entry.status === "pending")) blocked.add(state)
    return null
  }
  const entry={result:null, status:"pending"}
  state.entries.set(key,entry)
  queue.push({audio,fromMs,toMs,entry,state,mode})
  runNext()
  return entry
}

function runNext() {
  if(active || !queue.length)return
  active=true
  const {audio,fromMs,toMs,entry,state,mode}=queue.shift()
  for (const waiting of blocked) waiting.revision++
  blocked.clear()
  let worker,url,timeout,done=false
  const finish=result=>{
    if(done)return
    done=true
    clearTimeout(timeout)
    worker?.terminate()
    if(url)URL.revokeObjectURL(url)
    entry.result=result;entry.status=result?"ready":"declined"
    state.revision++
    active=false
    queueMicrotask(runNext)
  }
  try {
    const rate=audio.sampleRate, stride=rate>48000?Math.ceil(rate/48000):1, sampleRate=rate/stride
    const from=Math.round(fromMs*rate/1000),to=Math.round(toMs*rate/1000)
    const channels=Array.from({length:audio.numberOfChannels},(_,ch)=>{
      const pcm=audio.getChannelData(ch)
      if(from<0||to>pcm.length)throw new RangeError("invalid window")
      if(stride===1)return pcm.slice(from,to)
      return Float32Array.from({length:Math.floor((to-from)/stride)},(_,i)=>{
        let x=0
        for(let j=0;j<stride;j++)x+=pcm[from+i*stride+j]
        return x/stride
      })
    })
    const program="self.onmessage=e=>{const r=("+harmonicLayer.toString()+")(e.data);self.postMessage(r,r?r.channels.map(x=>x.buffer):[])}"
    url=URL.createObjectURL(new Blob([program],{type:"text/javascript"}))
    worker=new Worker(url)
    worker.onmessage=({data})=>finish(data)
    worker.onerror=()=>finish(null)
    worker.onmessageerror=()=>finish(null)
    timeout=setTimeout(()=>finish(null),4500)
    worker.postMessage({channels,sampleRate,mode},channels.map(x=>x.buffer))
  }catch{
    finish(null)
  }
}
