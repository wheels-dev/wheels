import sys,time,json,urllib.request,concurrent.futures,psutil
# cpu_pct below is process-relative: JVM user+system CPU seconds / wall seconds,
# i.e. percent of ONE core (100 = one saturated core), not a host-wide percentage.
url=sys.argv[1]; rps=float(sys.argv[2]); dur=float(sys.argv[3]); workers=int(sys.argv[4]); pid=int(sys.argv[5])
n=int(rps*dur); lat=[]; err=0; p=psutil.Process(pid); c0=p.cpu_times(); start=time.time()
def one(_):
    t=time.perf_counter()
    try:
        with urllib.request.urlopen(url,timeout=10) as r: r.read(); ok=r.status==200
        return (time.perf_counter()-t)*1000,0 if ok else 1
    except Exception: return (time.perf_counter()-t)*1000,1
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    futs=[]
    for i in range(n):
        target=start+i/rps; now=time.time()
        if target>now: time.sleep(target-now)
        futs.append(ex.submit(one,i))
    for f in futs:
        ms,e=f.result(); lat.append(ms); err+=e
wall=time.time()-start; c1=p.cpu_times(); cpu=(c1.user-c0.user)+(c1.system-c0.system)
lat.sort(); q=lambda x: lat[min(len(lat)-1,int(x*len(lat)))]
print(json.dumps({"url":url,"target_rps":rps,"duration_s":round(wall,2),"requests":n,"success":n-err,"errors":err,"achieved_rps":round((n-err)/wall,1),"p50_ms":round(q(.5),1),"p95_ms":round(q(.95),1),"p99_ms":round(q(.99),1),"cpu_s":round(cpu,2),"cpu_pct":round(cpu/wall*100,1),"cpu_ms_per_req":round(cpu*1000/max(1,n-err),2)}))
