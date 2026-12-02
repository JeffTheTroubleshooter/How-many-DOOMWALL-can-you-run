import os,time,sys
pids=[int(p) for p in os.popen("pgrep -x doomwall").read().split()]
tck=os.sysconf('SC_CLK_TCK')
def t(p):
    try: f=open(f'/proc/{p}/stat').read().rsplit(')',1)[1].split(); return int(f[11])+int(f[12])
    except: return 0
a={p:t(p) for p in pids}; time.sleep(10); b={p:t(p) for p in pids}
c=[(b[p]-a[p])/tck/10*100 for p in pids]
rss=[int(open(f'/proc/{p}/status').read().split('VmRSS:')[1].split()[0]) for p in pids]
print(f"{sys.argv[1]}: n={len(pids)} cpu avg={sum(c)/len(c):.2f}% of one core, max={max(c):.2f}%, total={sum(c):.0f}% ; RSS avg={sum(rss)/len(rss)/1024:.1f}MB max={max(rss)/1024:.1f}MB")
