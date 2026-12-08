"""Load test used for the 'Ramadan night replay': N concurrent users for D seconds.
Usage: python3 load.py https://<cloudfront-domain>/ 600 30"""
import threading,time,urllib.request,urllib.error,collections,sys
url,dur,n=sys.argv[1],int(sys.argv[2]),int(sys.argv[3])
c=collections.Counter();lock=threading.Lock();end=time.time()+dur
def w():
    while time.time()<end:
        try:
            r=urllib.request.urlopen(url,timeout=10);r.read();k=r.status
        except urllib.error.HTTPError as e:k=e.code
        except Exception:k='ERR'
        with lock:c[k]+=1
ts=[threading.Thread(target=w) for _ in range(n)];[t.start() for t in ts]
while any(t.is_alive() for t in ts):
    time.sleep(30);print(time.strftime('%H:%M:%S'),dict(c),flush=True)
print('TOTAL',dict(c),'req/s',round(sum(c.values())/dur,1),flush=True)
