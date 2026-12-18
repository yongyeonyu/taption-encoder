import test from 'node:test'
import assert from 'node:assert/strict'
import { session,serve } from './bridge.mjs'
import { request } from 'node:https'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync,rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { once } from 'node:events'
const fake=async rpc=>({id:rpc.id,jsonrpc:'2.0',result:{tools:[{name:'list_presets'},{name:'request_encode'}]}})
const make=(opts={})=>session({name:'Review',scope:'read',minutes:30,call:fake,disconnect(){},...opts})
const rpc={id:1,jsonrpc:'2.0',method:'tools/list'}
const write={...rpc,method:'tools/call',params:{name:'request_encode'}}
test('cross-session, timeout, single use and revoke',async()=>{
  let time=0
  const a=make({now:()=>time}),b=make({now:()=>time})
  const token=a.exchange(a.invite).access_token
  assert.throws(()=>a.exchange(a.invite))
  await assert.rejects(b.dispatch(token,rpc))
  assert.equal((await a.dispatch(token,rpc)).result.tools.length,1)
  await assert.rejects(a.dispatch(token,write),{status:403})
  time=600000
  assert.throws(()=>b.exchange(b.invite))
  time=1800000
  await assert.rejects(a.dispatch(token,rpc))
  const c=make({scope:'write'})
  const issued=c.exchange(c.invite)
  await c.dispatch(issued.access_token,write)
  c.revoke()
  await assert.rejects(c.dispatch(issued.access_token,rpc))
})
test('loopback TLS, single simultaneous exchange, MCP and REST enforce same scope', async t=>{
  const dir=mkdtempSync(join(tmpdir(),'agent-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  const pem=join(dir,'test.pem'), key=join(dir,'test.key')
  execFileSync('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-subj','/CN=127.0.0.1','-addext','subjectAltName=IP:127.0.0.1','-days','1','-keyout',key,'-out',pem],{stdio:'ignore'})
  const cert=readFileSync(pem),a=make()
  const server=serve({key:readFileSync(key),cert},a)
  server.listen(0,'127.0.0.1')
  await once(server,'listening')
  t.after(()=>server.close())
  const send=(path,body,bearer)=>new Promise((resolve,reject)=>{
    const req=request({hostname:'127.0.0.1',port:server.address().port,path,method:body?'POST':'GET',ca:cert,
      headers:{'content-type':'application/json',authorization:'Bearer '+(bearer||'')}},res=>{
      let data=''
      res.on('data',c=>data+=c)
      res.on('end',()=>resolve({status:res.statusCode,body:JSON.parse(data)}))
    })
    req.on('error',reject)
    req.end(JSON.stringify(body))
  })
  assert.equal((await send('/invite')).status,200)
  const results=await Promise.all([1,2].map(()=>send('/exchange',{code:a.invite})))
  assert.deepEqual(results.map(x=>x.status).sort(),[200,401])
  const token=results.find(x=>x.status===200).body.access_token
  assert.equal((await send('/mcp',rpc,token)).status,200)
  assert.equal((await send('/mcp',write,token)).status,403)
  assert.equal((await send('/v1/request_cancel',{},token)).status,403)
  assert.equal((await send('/v1/request_encode',{},token)).status,403)
  assert.equal((await send('/v1/list_presets',{},token)).status,200)
  assert.equal((await send('/v1/list_presets',{})).status,401)
  a.revoke()
  assert.equal((await send('/mcp',rpc,token)).status,401)
})
