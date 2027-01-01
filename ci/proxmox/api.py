# Stand-in for the Proxmox API: keeps VMs in memory, logs each call.
import json,re,ssl,sys,urllib.parse
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
vms={9000:{"name":"lab-ubuntu-2604","template":1,"cores":2,"memory":"2048","cpu":"host","ostype":"l26","scsihw":"virtio-scsi-single","scsi0":"local-lvm:base-9000-disk-0,discard=on,iothread=1,size=3584M","ide2":"local-lvm:vm-9000-cloudinit,media=cdrom","net0":"virtio=BC:24:11:00:00:01,bridge=lab0","boot":"order=scsi0","serial0":"socket","vga":"serial0","ciupgrade":0}}
pool={};run={};snaps={}
log=open(sys.argv[1],"a",buffering=1)
class H(BaseHTTPRequestHandler):
    def log_message(s,*a):pass
    def out(s,d,c=200):
        b=json.dumps({"data":d}).encode();s.send_response(c);s.send_header("Content-Type","application/json");s.send_header("Content-Length",str(len(b)));s.end_headers();s.wfile.write(b)
    def go(s):
        u=urllib.parse.urlparse(s.path);p=u.path.removeprefix("/api2/json");n=int(s.headers.get("Content-Length") or 0);raw=s.rfile.read(n).decode()
        q={k:v[0] for k,v in urllib.parse.parse_qs(u.query+"&"+raw,keep_blank_values=True).items()}
        m=s.command;log.write(json.dumps([m,p,q])+"\n")
        if "PVEAPIToken=opencode@pve!lab=" not in s.headers.get("Authorization",""):return s.out(None,401)
        t="UPID:pve:0000:0000:0000:x:1:opencode@pve!lab:"
        if p=="/version":return s.out({"version":"9.3.1","release":"9.3","repoid":"x"})
        if p=="/cluster/nextid":return s.out(str(next(i for i in range(100,999) if i not in vms)))
        if p=="/cluster/resources":return s.out([{"id":f"qemu/{i}","type":"qemu","node":"pve","vmid":i,"name":v.get("name"),"status":run.get(i,"stopped"),"pool":pool.get(i),"template":v.get("template",0),"maxcpu":int(v.get("cores",1)),"maxmem":int(v.get("memory",512))*1048576} for i,v in vms.items()])
        if p.startswith("/pools"):
            mem=[{"id":f"qemu/{i}","type":"qemu","vmid":i,"node":"pve"} for i in pool];return s.out({"members":mem} if p!="/pools" else [{"poolid":"opencode-lab",**({"members":mem} if "poolid" in q else {})}])
        if "/tasks/" in p:return s.out([{"n":1,"t":"TASK OK"}] if p.endswith("log") else {"status":"stopped","exitstatus":"OK","upid":t,"node":"pve","type":"x","id":"1","user":"opencode@pve","pid":1,"pstart":1,"starttime":1})
        if p=="/nodes/pve/storage/local-lvm/status":return s.out({"type":"lvmthin","content":"images","active":1,"enabled":1,"avail":1,"used":1,"total":2,"shared":0})
        if p=="/nodes/pve/qemu":return s.out([{"vmid":i,"name":v.get("name"),"status":run.get(i,"stopped")} for i,v in vms.items()])
        r=re.match(r"/nodes/pve/qemu/(\d+)(.*)",p)
        if not r:print("UNKNOWN",m,p,flush=True);return s.out(None,501)
        i=int(r[1]);p=r[2]
        if i not in vms:return s.out(None,500)
        v=vms[i]
        if p=="/clone" and (int(q["newid"]) in vms or q.get("name")=="broken"):return s.out(None,500)
        if p=="/clone":
            j=int(q["newid"]);vms[j]={k:x for k,x in v.items() if k!="template"};vms[j]["name"]=q.get("name");vms[j]["description"]=q.get("description","");vms[j]["scsi0"]=f"local-lvm:vm-{j}-disk-0,discard=on,iothread=1,size=3584M";vms[j]["ide2"]=f"local-lvm:vm-{j}-cloudinit,media=cdrom,size=4M"
            if "pool" in q:pool[j]=q["pool"]
            return s.out(t)
        if p=="/config" and m=="GET":return s.out({**{k:(int(x) if k in("cores","sockets","onboot","numa","template") else x) for k,x in v.items()},"digest":"0"*40})
        if p=="/pending":return s.out([{"key":k,"value":x} for k,x in v.items()])
        if p=="/config":
            for k in q.pop("delete","").split(","):v.pop(k,None)
            for k,x in q.items():
                if k=="scsi0" and "size=" not in x:x+=","+re.search("size=[^,]*",v["scsi0"])[0]
                if k=="ide2" and "local-lvm:cloudinit" in x:x=f"local-lvm:vm-{i}-cloudinit,media=cdrom,size=4M"
                v[k]=x
            return s.out(t)
        if p=="/resize":v["scsi0"]=re.sub("size=[^,]*","size="+q["size"],v["scsi0"]);return s.out(t)
        if p=="/status/current":return s.out({"status":run.get(i,"stopped"),"vmid":i,"name":v["name"],"qmpstatus":run.get(i,"stopped"),"cpus":2,"maxmem":1})
        if p.startswith("/status/"):run[i]="running" if "start" in p or "boot" in p else "stopped";return s.out(t)
        if p.startswith("/snapshot"):return s.out(t)
        if p=="/cloudinit":return s.out(None)
        if p in("","/") and m=="DELETE":vms.pop(i);pool.pop(i,None);return s.out(t)
        print("UNKNOWN",m,i,p,flush=True);s.out(None,501)
    do_GET=do_POST=do_PUT=do_DELETE=go
srv=ThreadingHTTPServer(("0.0.0.0",8006),H)
c=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);c.load_cert_chain(sys.argv[2],sys.argv[3]);srv.socket=c.wrap_socket(srv.socket,server_side=True);srv.serve_forever()
