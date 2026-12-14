#!/usr/bin/env python3
# SPDX-License-Identifier: 0BSD
"""abverdict: sequential A/B speed verdict from runq perf runs.
usage: abverdict.py --a OUT [OUT..] --b OUT [OUT..] [--sigma 0.01] [--min-effect 0.01] [--max-pairs 3] [--skip 60]
Each OUT is a runq --out dir (reads OUT/run/perf.tsv). Runs whose 60 s bins collapse
(min bin < 60% of run median) or that runq marked invalid in result.json (contention, throttling, game stopped) must be rerun.
Verdict after each pair: FASTER/SLOWER when |delta| > z*se, SAME when the 95% CI sits
inside +-min-effect, else MORE (run another pair, up to --max-pairs).
--bench: deterministic bench runs (runq class bench, SDK bench_frames + clock_frame_lock_hz; may run concurrently and
beside builds). Compares result.json bench.work_m_per_frame (CPU instructions minus spin per frame, lower = faster) and
bench.gpu_ms_per_frame, each with Welch statistics over the N runs per side (>= 2 each; noise comes from the runs)."""
import argparse,json,os,statistics as st,math,sys
SIGMA={'town4':0.004,'splitscreen4':0.0075,'splitscreen4-long':0.01}  # same-build run-to-run CV measured 11-10..11-15
def route_of(out):
    p=os.path.join(out,'run','perf.tsv') if os.path.isdir(out) else out
    for l in open(p):
        if l.startswith('# route'): return l.split('\t',1)[1].strip()
        if not l.startswith('#'): return '?'
    return '?'
def runq_invalid(out):
    # runq (11-23) marks a run invalid for contention / throttling / memory pressure / a game that stopped drawing;
    # that verdict is authoritative: result.json status 'invalid' (reason in note) or outside.valid_for_speed false.
    r=os.path.join(out,'result.json')
    try: j=json.load(open(r))
    except (OSError,ValueError): return None
    if j.get('status')=='invalid': return 'runq: '+(j.get('note') or 'invalid')
    if (j.get('outside') or {}).get('valid_for_speed') is False: return 'runq: outside load '+str(j['outside'].get('hot_s'))+' s hot'
    return None
def load(out,skip):
    p=os.path.join(out,'run','perf.tsv') if os.path.isdir(out) else out
    bad=runq_invalid(out) if os.path.isdir(out) else None
    t=[]
    for l in open(p):
        if l[0] in '#f': continue
        a=l.split('\t')
        try:
            if int(a[7])>0: t.append(float(a[1]))
        except (IndexError,ValueError): pass
    if len(t)<200: return None,'too few frames'
    s=t[0]+skip*1e3; t=[x for x in t if x>=s]
    fps=(len(t)-1)/((t[-1]-t[0])/1e3)
    bins=[];i=0
    while t[0]+(i+1)*60e3<=t[-1]:
        n=sum(1 for x in t if t[0]+i*60e3<=x<t[0]+(i+1)*60e3); bins.append(n/60); i+=1
    if bad: return fps,bad
    if bins and min(bins)<0.6*st.median(bins): return fps,'collapsed (min 60s bin %.1f vs median %.1f)'%(min(bins),st.median(bins))
    return fps,None
def verdict(a,b,sigma,eff,z=2.5):
    n=min(len(a),len(b)); d=st.mean(b[:n])/st.mean(a[:n])-1
    se=sigma*math.sqrt(2/n)
    if abs(d)>z*se: return ('FASTER' if d>0 else 'SLOWER'),d,se
    if abs(d)+1.96*se<eff: return 'SAME',d,se
    return 'MORE',d,se
def bench_of(out):
    try: j=json.load(open(os.path.join(out,'result.json')))
    except (OSError,ValueError): return None,'no result.json'
    b=j.get('bench')
    if not b: return None,'no bench result (window not reached?)'
    if j.get('status') not in ('done',None): return None,'runq status '+str(j.get('status'))
    if b.get('stall_frames') and b['stall_frames']>0.01*b['frames']: return None,'%d stall frames (guest clock ran on wall time)'%b['stall_frames']
    b=dict(b,solo=j.get('solo'))
    return b,None
def bench_verdict(a,b,eff,z=2.5):
    """a, b: per-run costs (lower = faster). Welch se of the relative difference; FASTER/SLOWER/SAME/MORE."""
    ma,mb=st.mean(a),st.mean(b); d=ma/mb-1   # >0: B costs less = faster
    se=math.sqrt(st.variance(a)/len(a)+st.variance(b)/len(b))/mb
    if abs(d)>z*se and abs(d)>0.002: return ('FASTER' if d>0 else 'SLOWER'),d,se
    if abs(d)+1.96*se<eff: return 'SAME',d,se
    return 'MORE',d,se
def main_bench(o):
    S={'A':[],'B':[]}
    for side,lst in (('A',o.a),('B',o.b)):
        for out in lst:
            b,bad=bench_of(out)
            print(side,out,('work %.1f M/frame (%s/1000 draws) spin %.1f gpu %.3f ms/frame fps %.1f rounds %s'%(b['work_m_per_frame'],b.get('work_per_kdraw','-'),b['spin_m_per_frame'],b['gpu_ms_per_frame'],b['fps'],b.get('round_work_m','-'))) if b else '-',('INVALID: '+bad) if bad else 'ok')
            if b: S[side].append(b)
    if len(S['A'])<2 or len(S['B'])<2: print('VERDICT RERUN (need >= 2 valid bench runs per side)'); return 2
    worst=0
    # work per 1000 draws cancels scene content (draws/frame differ ~5% between boots); a change that adds or removes
    # draws is judged on work per frame instead (--per-frame).
    kd=not o.per_frame and all(x.get('work_per_kdraw') for x in S['A']+S['B'])
    keys=[('work_per_kdraw','CPU work per 1000 draws')] if kd else [('work_m_per_frame','CPU work per frame')]
    if kd:
        da=st.mean(x['draws_per_frame'] for x in S['A']); db=st.mean(x['draws_per_frame'] for x in S['B'])
        print('draws/frame: A %.0f B %.0f (%+.1f%%)'%(da,db,100*(db/da-1)))
    # GPU ms/frame moves with load (6.7-10.2 ms in 3-at-once runs): judged only when every run had the machine alone
    if all(x.get('solo') for x in S['A']+S['B']): keys.append(('gpu_ms_per_frame','GPU time'))
    else: print('GPU time: not judged (needs --solo runs on both sides)')
    for key,lab in keys:
        a=[x[key] for x in S['A']]; b=[x[key] for x in S['B']]
        v,d,se=bench_verdict(a,b,o.min_effect)
        print('%s: A %.2f (cv %.2f%%) B %.2f (cv %.2f%%) -> %s delta %+.2f%% se %.2f%%'%(lab,st.mean(a),100*st.stdev(a)/st.mean(a),st.mean(b),100*st.stdev(b)/st.mean(b),v,100*d,100*se))
        worst=max(worst,3 if v=='MORE' else 0)
    return worst
if __name__=='__main__':
    ap=argparse.ArgumentParser(); ap.add_argument('--a',nargs='+',required=True); ap.add_argument('--b',nargs='+',required=True)
    ap.add_argument('--sigma',type=float,default=None); ap.add_argument('--min-effect',type=float,default=0.015)
    ap.add_argument('--max-pairs',type=int,default=3); ap.add_argument('--skip',type=float,default=60)
    ap.add_argument('--per-frame',action='store_true',help='bench: judge CPU work per frame, not per 1000 draws (for changes that add or remove draws)')
    ap.add_argument('--bench',action='store_true',help='deterministic bench runs: CPU work and GPU time, statistics over N runs')
    o=ap.parse_args(); A=[];B=[]
    if o.bench: sys.exit(main_bench(o))
    for side,lst,acc in (('A',o.a,A),('B',o.b,B)):
        for out in lst:
            f,bad=load(out,o.skip); print(side,out,'%.2f'%f if f else '-',('INVALID: '+bad) if bad else 'ok')
            if not bad: acc.append(f)
    routes={route_of(x) for x in o.a+o.b}
    if len(routes)!=1: print('VERDICT RERUN (routes differ: %s)'%sorted(routes)); sys.exit(2)
    r=routes.pop()
    if o.sigma is None:
        if r not in SIGMA: print('VERDICT RERUN (route %r has no measured noise; legacy routes vary 5-15%%, use a template route)'%r); sys.exit(2)
        o.sigma=SIGMA[r]
    n=min(len(A),len(B))
    if n==0: print('VERDICT RERUN (no valid pair)'); sys.exit(2)
    v,d,se=verdict(A,B,o.sigma,o.min_effect)
    if v=='MORE' and n>=o.max_pairs: v='SAME-WITHIN-NOISE'
    print('VERDICT %s delta %+.2f%% se %.2f%% pairs %d'%(v,100*d,100*se,n)); sys.exit(0 if v!='MORE' else 3)
