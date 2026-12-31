import {build} from 'esbuild'
import fs from 'node:fs'
import path from 'node:path'
import {execFileSync} from 'node:child_process'
import {createHash} from 'node:crypto'
import {fileURLToPath} from 'node:url'
process.chdir(path.dirname(fileURLToPath(import.meta.url)))
const lock = JSON.parse(fs.readFileSync('upstream.lock'))
const root = path.resolve(process.env.DSH_ROOT ?? '../.cache/dsh')
const git = (...args) => execFileSync('git',['-C',root,...args],{encoding:'utf8'}).trim()
if (git('rev-parse','HEAD') !== lock.commit || git('status','--porcelain') ||
    createHash('sha256').update(fs.readFileSync(root+'/pnpm-lock.yaml')).digest('hex') !== lock.pnpmSHA256)
  throw Error('Use a clean checkout matching upstream.lock')
fs.mkdirSync('../.cache',{recursive:true})
for (const mobile of [false,true]) {
  const outfile = mobile ? '../.cache/dsh.js' : '../.cache/reference.mjs'
  const result = await build({
    banner:mobile?{js:fs.readFileSync('env.js','utf8')+'\n;'}:undefined,
    absWorkingDir:process.cwd(),entryPoints:['probe.ts'],outfile,bundle:true,metafile:true,
    platform:mobile?'neutral':'node',format:mobile?'iife':'esm',target:'es2022',
    minify:mobile,
    mainFields:mobile?['main','module']:undefined,
    tsconfig:root+'/tsconfig.base.json',nodePaths:[path.resolve('node_modules')],
    alias:{
      'upstream-mock':root+'/packages/core/agent-loop/tests/mock-adapter.ts',
      'dsh-pi-ai-config':root+'/packages/llm/llm-pi-ai/src/config.ts',
      'dsh-pi-ai-discovery':root+'/packages/llm/llm-pi-ai/src/discovery.ts',
    },
    define:{UPSTREAM:JSON.stringify(lock.commit)},keepNames:true,
    plugins:[{name:'host',setup(b){
      b.onLoad({filter:/\/llm\/src\/attribution\.ts$/},({path:file})=>{
        const v = JSON.parse(fs.readFileSync(root+'/packages/llm/llm/package.json')).version
        return {loader:'ts', contents:fs.readFileSync(file,'utf8').replace(/import \{ createRequire \}[^\n]+/,'').replace(/const \{ version \} = createRequire[^\n]+/,'const version = '+JSON.stringify(v)).replaceAll('process.env.DSH_USER_AGENT_SUFFIX','undefined')}
      })
      if (mobile) b.onLoad({filter:/core\/tools\/src\/json-schema\.ts$/},({path:file})=>{
        // JSC formats native code with newlines. Require actual intrinsics in this realm.
        const src=fs.readFileSync(file,'utf8')
        const contents=src.replace('Function.prototype.toString.call(constructor) === `function ${name}() { [native code] }`',
          "constructor === (name === 'Array' ? Array : Object)")
        if(contents===src)throw Error('DSH schema patch no longer applies')
        return {contents,loader:'ts'}
      })
      if (mobile) b.onResolve({filter:/^(node:)?(async_hooks|buffer|crypto|events|os|util|util\/types|path|assert|assert\/strict|fs|fs\/promises|timers|timers\/promises|url|stream|stream\/web|http|https|net|tls|zlib|process|child_process|module|readline)$/},()=>({path:path.resolve('host.ts')}))
    }}]
  })
  if(mobile) {
    const js = fs.readFileSync(outfile,'utf8').replaceAll(path.relative(process.cwd(),root)+'/','upstream/')
    fs.writeFileSync(outfile,js)
  }
  const files = Object.keys(result.metafile.inputs).map(f=>path.resolve(f)).filter(f=>f.startsWith(root+'/')).map(f=>path.relative(root,f)).sort()
  if (mobile) fs.writeFileSync('inputs.txt',files.join('\n')+'\n')
  console.log(outfile,files.length,'upstream files')
}
// Package notices with the download. The iPhone target only needs its hash.
const notices=['LICENSE','vendor/cordis/LICENSE','vendor/cosmokit/LICENSE','vendor/schemastery/LICENSE']
const licenses=notices.map(n=>n+'\n'+fs.readFileSync(root+'/'+n,'utf8'))
licenses.push('zod\n'+fs.readFileSync('node_modules/zod/LICENSE','utf8'))
const file='../.cache/dsh.js'
fs.appendFileSync(file,'\n'+licenses.join('\n').split('\n').map(line=>'// '+line).join('\n')+'\n')
const dshVersion = JSON.parse(fs.readFileSync(root+'/packages/llm/llm/package.json','utf8')).version ?? ''
const digest=createHash('sha256').update(fs.readFileSync(file)).digest('hex')
const xcconfigLines = [
  'DSH_SHA256 = '+digest,
  'DSH_COMMIT = '+lock.commit,
  ...(dshVersion ? ['DSH_VERSION = '+dshVersion] : []),
  '#include? "Local.xcconfig"',
]
fs.writeFileSync('../ios/Runtime.xcconfig', xcconfigLines.join('\n')+'\n')
console.log('DSH SHA256',digest,'VERSION',dshVersion)
