import '../.cache/reference.mjs'
for(const scenario of ['success','denied','cancel']){
  globalThis.hostTool=(name,args)=>name==='calendar_list'?'09:00':scenario==='denied'?'':'verified 08:30'
  console.log(JSON.stringify(await globalThis.runProbe(scenario)))
}
