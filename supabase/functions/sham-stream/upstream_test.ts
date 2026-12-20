import {createServer} from "node:http";
import {strict as assert} from "node:assert";
import {buildUpstream,fetchOriginal,publicIpv4,requestPinned,segmentKey,sealSegment,openSegment,rewritePlaylist} from "./upstream.ts";

Deno.test("original host, port, path and exact direct URL",()=>{
  const a={base_url:"http://provider.example.com:8080/prefix",login:"user",passcode:"secret"};
  assert.equal(buildUpstream(a,"movie","12","mkv",null).href,
    "http://provider.example.com:8080/prefix/movie/user/secret/12.mkv");
  const direct="http://cdn.example.com:8081/live/abc.ts?token=a%2Bb";
  assert.equal(buildUpstream(a,"channel","12","ts",direct).href,direct);
});
Deno.test("block private/public special IPv4 addresses",()=>{
  for(const ip of ["127.0.0.1","10.0.0.1","169.254.169.254","192.168.0.1","100.64.0.1","172.16.1.1","224.0.0.1","0.0.0.0","192.0.2.1","198.18.0.1"])
    assert.equal(publicIpv4(ip),false,ip);
  assert.equal(publicIpv4("8.8.8.8"),true);
});
Deno.test("redirects retain original hostname, query and range; private redirect blocked",async()=>{
  const seen:string[]=[];
  const fake:typeof requestPinned=async(url,ip,method,headers)=>{
    seen.push(url.href+" "+ip+" "+headers.get("range"));
    if(seen.length===1)return new Response(null,{status:302,headers:{location:"http://cdn.example.com:8080/play.ts?sig=abc"}});
    return new Response("ok",{status:206});
  };
  const result=await fetchOriginal(new URL("http://provider.example.com/live/u/p/1.ts"),"GET",new Headers({range:"bytes=0-10"}),undefined,async()=>["8.8.8.8"],fake);
  assert.equal(result.response.status,206);await result.response.text();
  assert.equal(seen[1],"http://cdn.example.com:8080/play.ts?sig=abc 8.8.8.8 bytes=0-10");
  await assert.rejects(()=>fetchOriginal(new URL("http://provider.example.com/"),"GET",new Headers(),undefined,async()=>["10.0.0.1"],fake));
  const redirectPrivate:typeof requestPinned=async()=>new Response(null,{status:302,headers:{location:"http://127.0.0.1/secret"}});
  await assert.rejects(()=>fetchOriginal(new URL("http://provider.example.com/"),"GET",new Headers(),undefined,async()=>["8.8.8.8"],redirectPrivate));
});
Deno.test("pinned connection sends provider Host and original request path",async()=>{
  let seenHost="",seenPath="";
  const server=createServer((req,res)=>{
    seenHost=req.headers.host??"";seenPath=req.url??"";
    res.writeHead(200,{"Content-Type":"video/mp2t"});res.end("media");
  });
  await new Promise<void>(resolve=>server.listen(0,"127.0.0.1",resolve));
  try{
    const address=server.address();if(!address||typeof address==="string")throw Error("no address");
    const result=await requestPinned(new URL("http://provider.example.com:"+address.port+"/stream.ts?token=abc"),"127.0.0.1","GET",new Headers());
    assert.equal(await result.text(),"media");
    assert.equal(seenHost,"provider.example.com:"+address.port);
    assert.equal(seenPath,"/stream.ts?token=abc");
  }finally{await new Promise<void>((resolve,reject)=>server.close(err=>err?reject(err):resolve()));}
});
Deno.test("HLS manifest hides URLs and tokens are bound to one server",async()=>{
  const key=await segmentKey("test-secret");
  const original=new URL("http://provider.example.com/path/list.m3u8");
  const childTokens:string[]=[];
  const text=await rewritePlaylist('#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="keys/key.bin"\nseg.ts?secret=abc\n',original,async(url)=>{
    const token=await sealSegment(key,"row",url);childTokens.push(token);
    return "https://proxy.example.com/row?part="+token;
  });
  assert(!text.includes("provider.example.com"));assert(!text.includes("secret=abc"));
  assert.equal((await openSegment(key,"row",childTokens[1])).href,"http://provider.example.com/path/seg.ts?secret=abc");
  await assert.rejects(()=>openSegment(key,"other",childTokens[1]));
});
