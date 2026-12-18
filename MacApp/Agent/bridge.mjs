// One Mac user, one Encoder subprocess, one revocable agent per session.
// Only the owner process constructs a session. No account or access to Plan.
import { createServer } from 'node:https'
import { randomBytes, randomUUID, createHash, timingSafeEqual } from 'node:crypto'
import { createInterface } from 'node:readline'
import { spawn } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { pathToFileURL } from 'node:url'
const secret = () => randomBytes(32).toString('base64url')
const hash = value => createHash('sha256').update(value).digest()
const matches = (stored, value) => stored && typeof value === 'string' && timingSafeEqual(hash(value), stored)
const tools = ['list_videos','list_presets','recommend_preset','preview_encode','request_encode','get_changes','get_command_results','get_progress','request_cancel']
const fail = status => { throw Object.assign(new Error('Unavailable'), {status}) }

export function session({name,scope,minutes,call,disconnect,now=Date.now}) {
  if (typeof name !== 'string' || !/^[\p{L}\p{N}_ .-]{1,48}$/u.test(name) || !['read','write'].includes(scope) ||
      !Number.isInteger(minutes) || minutes < 1 || minutes > 1440) fail(400)
  const id = randomUUID(), invite = secret(), start = now(), expires = start + minutes * 60000
  let ticket = hash(invite), token, closed = false
  function revoke() {
    if (!closed) { closed = true; ticket = token = null; disconnect() }
  }
  function active() {
    if (now() >= expires) revoke()
    if (closed) fail(401)
  }
  function exchange(code) {
    active()
    if (now() >= start + 600000 || !matches(ticket,code)) fail(401)
    ticket = null
    const key = secret()
    token = hash(key)
    return {product:'encoder',agentId:id,name,scope,expires,access_token:key}
  }
  async function dispatch(key,rpc) {
    active()
    if (!matches(token,key)) fail(401)
    if (!rpc || rpc.jsonrpc !== '2.0' || !['string','number'].includes(typeof rpc.id)) fail(400)
    if (!['initialize','tools/list','tools/call','ping'].includes(rpc.method)) fail(400)
    if (rpc.method === 'tools/call') {
      const tool = rpc.params?.name
      if (!tools.includes(tool)) fail(400)
      if (scope !== 'write' && ['request_encode','request_cancel'].includes(tool)) fail(403)
    }
    const response = await call(rpc)
    active()
    if (scope !== 'write' && response.result?.tools)
      response.result.tools = response.result.tools.filter(t=>!['request_encode','request_cancel'].includes(t.name))
    return response
  }
  return {invite,id,expires,exchange,dispatch,revoke}
}

export function serve(tls,agent) {
  const server = createServer(tls, async (req,res)=>{
    const send = (status,payload) => {
      res.writeHead(status,{'Content-Type':'application/json','Cache-Control':'no-store','X-Content-Type-Options':'nosniff'})
      res.end(JSON.stringify(payload))
    }
    try {
      if (req.headers.origin || req.headers.host !== '127.0.0.1:'+server.address().port) fail(403)
      if (req.method==='GET' && req.url==='/invite')
        return send(200,{product:'encoder',instructions:'POST the one-time fragment as JSON {"code":"…"} to /exchange within ten minutes. Store the bearer in a keychain.'})
      if (req.method!=='POST' || !/^application\/json(?:;|$)/i.test(req.headers['content-type']||'')) fail(400)
      let size=0, parts=[]
      for await (const part of req) { if ((size+=part.length)>12000) fail(413); parts.push(part) }
      const body=JSON.parse(Buffer.concat(parts).toString())
      if (req.url==='/exchange') return send(200,agent.exchange(body.code))
      const key=/^Bearer ([\w-]{43})$/.exec(req.headers.authorization??'')?.[1]
      if (req.url==='/mcp') {
        if (body.method==='notifications/initialized' && body.id===undefined) {
          await agent.dispatch(key,{jsonrpc:'2.0',id:0,method:'ping'})
          return send(202)
        }
        return send(200,await agent.dispatch(key,body))
      }
      const tool=req.url.match(/^\/v1\/([a-z_]+)$/)?.[1]
      if (!tools.includes(tool)) fail(404)
      const result=await agent.dispatch(key,{jsonrpc:'2.0',id:randomUUID(),method:'tools/call',params:{name:tool,arguments:body}})
      if (['get_changes','get_command_results','get_progress'].includes(tool) && !result.error && !result.result.isError) {
        const etag='"'+hash(JSON.stringify(result.result)).toString('hex')+'"'
        res.setHeader('ETag',etag)
        if (req.headers['if-none-match']===etag) return send(304)
      }
      send(result.error?400:result.result.isError?409:200,result.result??result.error)
    } catch(e) { send([400,401,403,404,413].includes(e.status)?e.status:400,{error:'Request denied'}) }
  })
  server.requestTimeout=10000
  return server
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
  const [app,cert,key,name,scope,duration,port]=process.argv.slice(2)
  if (!process.stdout.isTTY || !process.stdin.isTTY || !app?.startsWith('/') ||
      !Number.isInteger(+port) || +port<1024 || +port>65535) throw Error('Run from the owner terminal with the documented arguments')
  const tls={cert:readFileSync(cert),key:readFileSync(key),minVersion:'TLSv1.2'}
  const pending=new Map()
  function call(rpc) {
    if (pending.size>=8) fail(400)
    return new Promise((resolve,reject)=>{
      const id=randomUUID()
      const timer=setTimeout(()=>{ pending.delete(id);reject(Error('Timeout')) },15000)
      pending.set(id,reply=>{ clearTimeout(timer);resolve({...reply,id:rpc.id}) })
      child.stdin.write(JSON.stringify({...rpc,id})+'\n')
    })
  }
  const agent=session({name,scope,minutes:+duration,call,disconnect:()=>child.stdin.end()})
  const child=spawn(app,['--encoder-mcp'],{stdio:['pipe','pipe','ignore'],env:{...process.env,BOKKI_AGENT_NAME:name,BOKKI_AGENT_UNTIL:String(agent.expires/1000)}})
  const server=serve(tls,agent)
  function stop() { agent.revoke(); server.close(); process.exit(0) }
  child.on('error',stop).on('exit',stop)
  child.stdin.on('error',stop)
  createInterface({input:child.stdout}).on('line',line=>{
    try { const reply=JSON.parse(line);pending.get(reply.id)?.(reply);pending.delete(reply.id) } catch {}
  })
  process.once('SIGINT',stop).once('SIGTERM',stop)
  process.stdin.once('end',stop).resume()
  setTimeout(stop,Math.max(1,agent.expires-Date.now()))
  await call({jsonrpc:'2.0',id:1,method:'initialize'})
  server.listen(+port,'127.0.0.1',()=>console.log('https://127.0.0.1:'+port+'/invite#'+agent.invite))
}
