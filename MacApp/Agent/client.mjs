// Pass the bearer on stdin from the system credential store. No command-line key.
import {request} from 'node:https'
import {readFileSync} from 'node:fs'
const [cert,port,method,input='{}']=process.argv.slice(2)
if (!['list_videos','list_presets','recommend_preset','preview_encode','request_encode','get_changes','get_command_results','get_progress','request_cancel'].includes(method)) throw Error('Unknown operation')
const token=readFileSync(0,'utf8').trim()
if (!/^[\w-]{43}$/.test(token)) throw Error('Expected bearer on stdin')
const req=request({hostname:'127.0.0.1',port:+port,ca:readFileSync(cert),method:'POST',path:'/v1/'+method,
  headers:{'content-type':'application/json',authorization:'Bearer '+token}},res=>{
  if(res.statusCode!==200) process.exitCode=1
  res.pipe(process.stdout)
})
req.on('error',()=>{ console.error('Connection failed');process.exitCode=1 })
req.setTimeout(18000,()=>req.destroy())
req.end(JSON.stringify(JSON.parse(input)))
