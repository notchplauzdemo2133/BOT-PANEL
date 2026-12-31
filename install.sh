#!/usr/bin/env bash
# BusterNodes Bot Host - single file installer (Ubuntu 22.04+ / Debian 12+)
set -e
[ "$(id -u)" = 0 ] || { echo "Please run as root: sudo bash install.sh"; exit 1; }
[ -d /run/systemd/system ] || { echo "A VPS with systemd is required"; exit 1; }
APP=/opt/bnpanel; SVC=/etc/systemd/system/bnpanel.service
OLD=$(grep -o 'PORT=[0-9]*' $SVC 2>/dev/null | cut -d= -f2 || true); PORT=${PORT:-${OLD:-8080}}
if [ -z "$HOST" ] && grep -qsE "host='127.0.0.1'|HOST=127.0.0.1" $APP/app.py $SVC; then HOST=127.0.0.1; fi
HOST=${HOST:-0.0.0.0}
ADMIN_USER=${ADMIN_USER:-admin}; ADMIN_PASS=${ADMIN_PASS:-admin}
# Optional: direct image link for the panel background
BACKGROUND=${BACKGROUND:-}

echo "INSTALLING DEPENDENCIES..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip curl ca-certificates >/dev/null
NV=$(node -v 2>/dev/null | cut -dv -f2 | cut -d. -f1 || true)
if [ "${NV:-0}" -lt 18 ]; then
  curl -fsSL https://deb.nodesource.com/setup_24.x | bash - >/dev/null
  apt-get install -y -qq nodejs >/dev/null
fi
mkdir -p $APP/bots $APP/data $APP/logs
chmod 755 $APP $APP/bots; chmod 700 $APP/data $APP/logs
python3 -m venv $APP/venv
$APP/venv/bin/pip install -q flask psutil waitress

cat > $APP/app.py <<'PYEOF'
import io, os, re, stat, time, shutil, sqlite3, secrets, threading, subprocess as sp
from datetime import date
from functools import wraps
from contextlib import contextmanager
import psutil
from flask import Flask, request, session, redirect, abort, flash, render_template_string, g, url_for, send_file
from werkzeug.security import generate_password_hash as hp, check_password_hash as cp

R='/opt/bnpanel'; DB=R+'/data/panel.db'; KEY=R+'/data/secret'
def connect():
    c=sqlite3.connect(DB,timeout=10); c.row_factory=sqlite3.Row; return c
def q(sql,*a):
    c=connect()
    with c: rows=c.execute(sql,a).fetchall()
    c.close(); return rows
def one(sql,*a):
    r=q(sql,*a); return r[0] if r else None

q('create table if not exists users(id integer primary key autoincrement,name text unique,pw text,admin int,must int)')
q('''create table if not exists bots(id integer primary key autoincrement,name text,owner int,rt text,
  main text,ram int,disk int,cores int,pct int,expiry text,want int default 0)''')
q('create table if not exists conf(k text primary key,v text)')
if not one('select 1 from users'):
    q('insert into users(name,pw,admin,must) values(?,?,1,?)',os.environ['ADMIN_USER'],
      hp(os.environ['ADMIN_PASS']),int(os.environ['ADMIN_PASS']=='admin'))
if not os.path.exists(KEY):
    with open(KEY,'w') as f: f.write(secrets.token_hex(32))
app=Flask(__name__)
app.secret_key=open(KEY).read()
app.config.update(SESSION_COOKIE_SAMESITE='Strict',MAX_CONTENT_LENGTH=20*1024*1024)

def run(*a): return sp.run(a,capture_output=True,text=True).stdout.strip()
def bdir(i): return f'{R}/bots/{i}'
def blog(i): return f'{R}/logs/{i}.log'
def active(i): return run('systemctl','is-active',f'bnbot{i}') in ('active','activating')
def expired(b): return bool(b['expiry']) and b['expiry']<date.today().isoformat()
def used(i):
    t=0
    for p,_,fs in os.walk(bdir(i)):
        for f in fs:
            try: t+=os.lstat(os.path.join(p,f)).st_size
            except OSError: pass
    return t//1048576
def stop(i):
    run('systemctl','stop',f'bnbot{i}'); run('systemctl','reset-failed',f'bnbot{i}')
def start(b):
    i=b['id']; d=bdir(i)
    if expired(b) or used(i)>b['disk'] or active(i): return
    m="'"+b['main'].replace("'","")+"'"
    if b['rt']=='python':
        cmd=f'[ -d .venv ] || python3 -m venv .venv; [ -f requirements.txt ] && .venv/bin/pip install -r requirements.txt; exec .venv/bin/python -u ./{m}'
    else:
        cmd=f'[ -f package.json ] && npm install --omit=dev; exec node ./{m}'
    props=[f'WorkingDirectory={d}',f'MemoryMax={b["ram"]}M','MemorySwapMax=0',f'CPUQuota={b["cores"]*b["pct"]}%',
      'TasksMax=200','Restart=on-failure','RestartSec=10','NoNewPrivileges=yes','PrivateTmp=yes',
      f'StandardOutput=append:{blog(i)}',f'StandardError=append:{blog(i)}']
    a=['systemd-run',f'--unit=bnbot{i}','--collect',f'--uid=bnb{i}',f'--setenv=HOME={d}']
    for p in props: a+=['-p',p]
    run(*a,'/bin/bash','-c',cmd)

def watch():
    while True:
        try:
            for b in q('select * from bots'):
                i=b['id']
                if expired(b) or used(i)>b['disk']:
                    if active(i): stop(i)
                elif b['want'] and not active(i): start(b)
                if os.path.exists(blog(i)) and os.path.getsize(blog(i))>5*1048576: os.truncate(blog(i),0)
        except Exception as e: print(e)
        time.sleep(20)

@app.before_request
def guard():
    g.u=one('select * from users where id=?',session.get('uid'))
    session.setdefault('csrf',secrets.token_hex(16))
    if request.method=='POST' and request.form.get('csrf')!=session['csrf']: abort(400)
    if g.u and g.u['must'] and request.path not in ('/profile','/logout'):
        flash('Please change the default password first'); return redirect('/profile')
def auth(admin=False):
    def deco(f):
        @wraps(f)
        def w(*a,**k):
            if not g.u: return redirect('/login')
            if admin and not g.u['admin']: abort(403)
            return f(*a,**k)
        return w
    return deco
def conf(k,d):
    r=one('select v from conf where k=?',k); return r['v'] if r else d
def page(v,**k):
    return render_template_string(T,v=v,brand=conf('brand','BusterNodes Bot Host'),accent=conf('accent','#7c6cff'),bg=conf('bg',''),**k)
def stats(b):
    i=b['id']; on=active(i); mem=0; up=0
    if on:
        m=run('systemctl','show',f'bnbot{i}','-p','MemoryCurrent','--value')
        t=run('systemctl','show',f'bnbot{i}','-p','ActiveEnterTimestampMonotonic','--value')
        if m.isdigit() and len(m)<15: mem=int(m)//1048576
        if t.isdigit() and int(t): up=max(0,int(time.monotonic()-int(t)/1e6))
    return dict(on=on,dead=expired(b),mem=mem,du=used(i),up=up)
def mybot(i):
    b=one('select * from bots where id=?',i)
    if not b or not (g.u['admin'] or b['owner']==g.u['id']): abort(404)
    return b

fails={}
@app.route('/login',methods=['GET','POST'])
def login():
    if request.method=='POST':
        ip=request.headers.get('CF-Connecting-IP',request.remote_addr) if request.remote_addr=='127.0.0.1' else request.remote_addr; n,t=fails.get(ip,(0,0))
        if n>=5 and time.time()-t<300: flash('Too many attempts. Wait 5 minutes.')
        else:
            u=one('select * from users where name=?',request.form['name'])
            if u and cp(u['pw'],request.form['pw']):
                fails.pop(ip,None); session.clear(); session['uid']=u['id']; return redirect('/')
            fails[ip]=(n+1,time.time()); flash('Wrong username or password')
    return page('login')
@app.route('/logout',methods=['POST'])
def logout():
    session.clear(); return redirect('/login')
@app.route('/profile',methods=['GET','POST'])
@auth()
def profile():
    if request.method=='POST':
        f=request.form
        if not cp(g.u['pw'],f['old']): flash('Current password is incorrect')
        elif len(f['new'])<8: flash('New password must be at least 8 characters')
        else:
            q('update users set pw=?,must=0 where id=?',hp(f['new']),g.u['id']); flash('Password changed'); return redirect('/')
    return page('profile')

@app.route('/')
@auth()
def home():
    rows=q('select * from bots') if g.u['admin'] else q('select * from bots where owner=?',g.u['id'])
    bots=[dict(b,**stats(b)) for b in rows]
    return page('home',bots=bots,running=sum(b['on'] for b in bots))
@app.route('/bot/<int:i>/<act>',methods=['POST'])
@auth()
def action(i,act):
    b=mybot(i)
    if act=='delete':
        if not g.u['admin']: abort(403)
        stop(i); q('delete from bots where id=?',i)
        shutil.rmtree(bdir(i),ignore_errors=True); run('userdel',f'bnb{i}')
        if os.path.exists(blog(i)): os.remove(blog(i))
        return redirect('/')
    if act=='clear':
        if os.path.exists(blog(i)): os.truncate(blog(i),0)
        flash('Console cleared')
    if act in ('stop','restart'): stop(i); q('update bots set want=0 where id=?',i)
    if act in ('start','restart'):
        if expired(b): flash('This bot has expired. Ask an admin to renew it.')
        elif used(i)>b['disk']: flash('Disk limit reached. Delete some files.')
        else: q('update bots set want=1 where id=?',i); start(b)
    return redirect(request.referrer or '/')

DIRF=os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW
def parts(rel):
    p=[x for x in rel.split('/') if x]
    if any(x in ('.','..') or '\0' in x for x in p): abort(400)
    return p
def leaf(name):
    if parts(name)!=[name]: abort(400)
    return name
@contextmanager
def folder(i,rel):
    # Every folder is opened with O_NOFOLLOW so a bot symlink cannot reach root files
    fds=[]
    try:
        try:
            fds.append(os.open(bdir(i),DIRF))
            for x in parts(rel): fds.append(os.open(x,DIRF,dir_fd=fds[-1]))
        except OSError: abort(404)
        yield fds[-1]
    finally:
        for fd in fds: os.close(fd)
def fopen(fd,name,flags):
    try: h=os.open(leaf(name),flags|os.O_NOFOLLOW|os.O_NONBLOCK,0o600,dir_fd=fd)
    except OSError: abort(400)
    if not stat.S_ISREG(os.fstat(h).st_mode): os.close(h); abort(400)
    return h
def owner(i): return int(run('id','-u',f'bnb{i}'))
def save(b,fd,name,data):
    if used(b['id'])+len(data)//1048576>b['disk']: flash('This exceeds the disk limit'); return
    u=owner(b['id'])
    with os.fdopen(fopen(fd,name,os.O_WRONLY|os.O_CREAT),'wb') as f:
        f.truncate(0); f.write(data); os.fchown(f.fileno(),u,-1)
    flash(name+' saved')
def remove(fd,name):
    if stat.S_ISDIR(os.stat(name,dir_fd=fd,follow_symlinks=False).st_mode):
        sub=os.open(name,DIRF,dir_fd=fd)
        try:
            for n in os.listdir(sub): remove(sub,n)
        finally: os.close(sub)
        os.rmdir(name,dir_fd=fd)
    else: os.unlink(name,dir_fd=fd)
def tail(i):
    if not os.path.exists(blog(i)): return ''
    with open(blog(i),'rb') as f:
        f.seek(max(0,os.path.getsize(blog(i))-12000)); return f.read().decode('utf-8','replace')
@app.route('/bot/<int:i>')
@auth()
def console(i):
    b=mybot(i)
    return page('console',b=b,s=stats(b),log=tail(i),tab='console')
@app.route('/bot/<int:i>/live')
@auth()
def live(i):
    b=mybot(i); return dict(stats(b),log=tail(i))
@app.route('/bot/<int:i>/files',methods=['GET','POST'])
@auth()
def files(i):
    b=mybot(i); f=request.form
    d='/'.join(parts(request.args.get('d','')))
    if request.method=='POST':
        with folder(i,d) as fd:
            for u in request.files.getlist('file'):
                if u.filename: save(b,fd,os.path.basename(u.filename),u.read())
            try:
                if f.get('delete'): remove(fd,leaf(f['delete'])); flash('Deleted')
                elif f.get('mkdir'):
                    n=leaf(f['mkdir']); u=owner(i)
                    os.mkdir(n,0o700,dir_fd=fd); os.chown(n,u,-1,dir_fd=fd,follow_symlinks=False); flash('Folder created')
                elif f.get('old'):
                    old,new=leaf(f['old']),leaf(f['new'])
                    if new in os.listdir(fd): flash('That name already exists')
                    else: os.rename(old,new,src_dir_fd=fd,dst_dir_fd=fd); flash('Renamed')
                elif f.get('name'):
                    save(b,fd,f['name'],f['text'].replace('\r\n','\n').encode())
                    return redirect(url_for('files',i=i,d=d,f=f['name']))
            except OSError: flash('That action failed')
        return redirect(url_for('files',i=i,d=d))
    name=request.args.get('f',''); text=None; items=[]
    with folder(i,d) as fd:
        for n in os.listdir(fd):
            st=os.stat(n,dir_fd=fd,follow_symlinks=False)
            if stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode):
                items.append((not stat.S_ISDIR(st.st_mode),n.lower(),n,st.st_size))
        sizes={n:sz for isf,_,n,sz in items if isf}
        if name in sizes:
            with os.fdopen(fopen(fd,name,os.O_RDONLY),'rb') as h:
                if 'dl' in request.args: return send_file(io.BytesIO(h.read()),as_attachment=True,download_name=name)
                if sizes[name]<=200000:
                    try: text=h.read().decode()
                    except UnicodeDecodeError: pass
            if text is None: flash('This file cannot be opened in the editor. Download it instead.')
        elif 'new' in request.args: name,text='',''
    crumbs=[(x,'/'.join(d.split('/')[:k+1])) for k,x in enumerate(parts(d))]
    return page('files',b=b,d=d,crumbs=crumbs,items=[(not isf,n,sz) for isf,_,n,sz in sorted(items)],name=name,text=text,tab='files')
@app.errorhandler(413)
def toobig(e):
    return 'Upload is larger than 20 MB. Go back and upload a smaller file.',413
@app.route('/bot/<int:i>/settings',methods=['GET','POST'])
@auth()
def settings(i):
    b=mybot(i)
    if request.method=='POST':
        main=request.form['main']; name=request.form['name'].strip()[:40]
        rt='node' if request.form['rt']=='node' else 'python'
        if not name or not re.fullmatch(r'\w[\w.\-]*',main): flash('Invalid bot name or file name')
        else:
            was=active(i); stop(i); q('update bots set name=?,main=?,rt=? where id=?',name,main,rt,i)
            if was: start(mybot(i))
            flash('Settings saved')
        return redirect(f'/bot/{i}/settings')
    return page('settings',b=b,tab='settings')

@app.route('/admin',methods=['GET','POST'])
@app.route('/admin/<tab>')
@auth(True)
def admin(tab='usage'):
    f=request.form
    if request.method=='POST':
        do=f['do']
        if do=='user':
            if not re.fullmatch(r'\w{3,20}',f['name']) or len(f['pw'])<8: flash('Username must be 3-20 characters, password 8 or more')
            elif one('select 1 from users where name=?',f['name']): flash('That username already exists')
            else: q('insert into users(name,pw,admin,must) values(?,?,0,0)',f['name'],hp(f['pw'])); flash('User created')
        elif do=='brand':
            q("insert or replace into conf values('brand',?)",f['brand'])
            if re.fullmatch(r'#[0-9a-fA-F]{6}',f['accent']): q("insert or replace into conf values('accent',?)",f['accent'])
            bg=f.get('bg','').strip()
            if not bg or re.fullmatch(r'https?://[^\s"\'()<>\\]+',bg):
                q("insert or replace into conf values('bg',?)",bg); flash('Settings saved')
            else: flash('Background must be a direct http or https image link')
        else:
            try:
                lim=[max(1,int(f[k])) for k in ('ram','disk','cores','pct')]
                lim[2]=min(lim[2],os.cpu_count()); lim[3]=min(lim[3],100)
                main=f['main']; assert re.fullmatch(r'\w[\w.\-]*',main)
                exp=date.fromisoformat(f['expiry']).isoformat() if f['expiry'] else ''
                vals=(f['name'][:40],int(f['owner']),main,*lim,exp)
            except (ValueError,AssertionError): flash('Please check the form values'); return redirect(request.referrer or '/admin')
            if do=='edit':
                i=int(f['id']); was=active(i); stop(i)
                q('update bots set name=?,owner=?,main=?,ram=?,disk=?,cores=?,pct=?,expiry=? where id=?',*vals,i)
                if was: start(one('select * from bots where id=?',i))
                flash('Bot updated')
            else:
                c=connect()
                with c: i=c.execute('insert into bots(name,owner,main,ram,disk,cores,pct,expiry,rt) values(?,?,?,?,?,?,?,?,?)',
                  (*vals,'node' if f['rt']=='node' else 'python')).lastrowid
                c.close()
                run('useradd','-r','-M','-s','/usr/sbin/nologin',f'bnb{i}')
                os.makedirs(bdir(i),mode=0o700,exist_ok=True); shutil.chown(bdir(i),f'bnb{i}')
                flash('Bot created. Now upload your files.'); return redirect(f'/bot/{i}')
        return redirect(request.referrer or '/admin')
    m=psutil.virtual_memory(); d=psutil.disk_usage('/')
    stats=[('CPU',f'{psutil.cpu_percent(.3)}%',psutil.cpu_percent()),('CPU cores',os.cpu_count(),0),
      ('RAM',f'{m.used/2**30:.1f} / {m.total/2**30:.1f} GB',m.percent),('Disk',f'{d.used/2**30:.0f} / {d.total/2**30:.0f} GB',d.percent)]
    edit=one('select * from bots where id=?',request.args.get('edit'))
    return page('admin',tab=tab,bots=q('select * from bots'),stats=stats,users=q('select * from users'),e=edit,cores=os.cpu_count())

T=r'''<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>{{brand}}</title>
<style>
:root{--a:{{accent}};--bg:#040507;--s:rgba(13,15,22,.82);--s2:#161926;--l:#232736;--t:#eef0f6;--m:#8b91a5;--ok:#4ade80;--no:#fb7185}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(900px 500px at 80% -10%,color-mix(in srgb,var(--a) 18%,transparent),transparent),var(--bg);background-attachment:fixed;color:var(--t);font:15px/1.5 system-ui,sans-serif;min-height:100vh}
a{color:inherit;text-decoration:none}
aside{position:fixed;inset:0 auto 0 0;width:232px;background:var(--s);border-right:1px solid var(--l);padding:18px 12px;display:flex;flex-direction:column;gap:3px;overflow-y:auto}
.logo{font-weight:700;font-size:17px;padding:0 10px 8px}.logo:before{content:"";display:inline-block;width:11px;height:11px;border-radius:4px;background:var(--a);margin-right:9px;box-shadow:0 0 14px var(--a)}
.sec{font-size:11px;letter-spacing:.08em;text-transform:uppercase;color:var(--m);padding:14px 12px 4px}
aside a{padding:9px 12px;border-radius:10px;color:var(--m);white-space:nowrap}
aside a:hover{color:var(--t);background:var(--s2)}aside a.on{color:var(--t);background:color-mix(in srgb,var(--a) 22%,transparent)}
main{max-width:1040px;margin:auto;padding:24px}.side{margin-left:232px}
h1{font-size:25px;margin:0 0 16px}h2{font-size:16px;margin:0 0 12px}
.tabs{display:flex;gap:6px;background:var(--s);border:1px solid var(--l);border-radius:14px;padding:5px;margin-bottom:16px}
.tabs a{flex:1;text-align:center;padding:9px 6px;border-radius:10px;color:var(--m)}.tabs a.on{background:var(--a);color:#fff}
.grid{display:grid;gap:14px;grid-template-columns:repeat(auto-fit,minmax(min(100%,230px),1fr));margin-bottom:14px}
.stats{grid-template-columns:repeat(auto-fit,minmax(140px,1fr))}
.box{background:var(--s);border:1px solid var(--l);border-radius:18px;padding:18px;margin-bottom:14px;min-width:0}.grid .box{margin:0}
.stat b{display:block;font-size:21px}
.bar{height:6px;background:var(--s2);border-radius:9px;overflow:hidden;margin-top:8px}.bar i{display:block;height:100%;background:var(--a)}
label{display:block;color:var(--m);font-size:13px;margin-bottom:12px}
input,select,textarea{display:block;width:100%;padding:10px 12px;margin-top:4px;background:var(--bg);color:var(--t);border:1px solid var(--l);border-radius:11px;font:inherit}
input[type=color]{height:44px;padding:4px}
textarea{height:58vh;font:13px/1.6 monospace;white-space:pre}
button,.btn{display:inline-block;padding:8px 15px;border-radius:11px;border:1px solid var(--l);background:var(--s2);color:var(--t);font:inherit;cursor:pointer;transition:.15s}
button:hover,.btn:hover{border-color:var(--a);transform:translateY(-1px)}
.go{background:var(--a);border-color:var(--a);color:#fff}.red{color:var(--no)}
:focus-visible{outline:2px solid var(--a);outline-offset:2px}
form.in{display:inline}.row{display:flex;flex-wrap:wrap;gap:8px;align-items:center}.row input,.row select{width:auto;flex:1;min-width:140px;margin:0}
.m{color:var(--m)}.push{margin-left:auto}
.pill{display:inline-block;padding:3px 12px;border-radius:99px;font-size:13px;background:color-mix(in srgb,var(--no) 16%,transparent);color:var(--no)}
.pill.up{background:color-mix(in srgb,var(--ok) 16%,transparent);color:var(--ok)}
.file{display:flex;flex-wrap:wrap;gap:8px;align-items:center;padding:10px 0;border-top:1px solid var(--l)}.file>a:first-child{margin-right:auto;word-break:break-all}
.file button,.file .btn{padding:4px 11px;font-size:13px}
pre{background:#05060a;border:1px solid var(--l);border-radius:12px;padding:14px;height:56vh;overflow:auto;white-space:pre-wrap;word-break:break-word;font-size:12px;margin:12px 0 0}
.flash{border-color:var(--a)}.login{max-width:370px;margin:12vh auto}.login button{width:100%}
@media(max-width:760px){aside{position:sticky;top:0;z-index:5;width:auto;flex-direction:row;align-items:center;overflow-x:auto;padding:8px}.logo,.sec{display:none}.side{margin:0}main{padding:14px}}
#bg{position:fixed;inset:0;z-index:-1;background:center/cover no-repeat}#bg:after{content:"";position:absolute;inset:0;background:rgba(3,4,8,.62)}
.box,.tabs,aside{backdrop-filter:blur(12px)}
.box{animation:rise .35s ease both;transition:border-color .25s,box-shadow .25s}.box:hover{border-color:color-mix(in srgb,var(--a) 45%,var(--l))}
button,.btn,aside a,.tabs a{position:relative;overflow:hidden;transition:transform .18s,box-shadow .35s,border-color .25s,background-color .25s}
button:active,.btn:active,aside a:active,.tabs a:active{transform:scale(.94)}
.glow{animation:glow .9s ease-out}
.ripple{position:absolute;border-radius:50%;background:rgba(255,255,255,.35);pointer-events:none;transform:scale(0);animation:ripple .6s ease-out forwards}
@keyframes glow{0%,45%{box-shadow:0 0 0 2px var(--a),0 0 22px 6px var(--a)}100%{box-shadow:0 0 0 0 transparent}}
@keyframes ripple{to{transform:scale(2.5);opacity:0}}
@keyframes rise{from{opacity:0;transform:translateY(8px)}}
@media(prefers-reduced-motion:reduce){*{transition:none!important}.box,.ripple{animation:none!important}.ripple{display:none}}
</style>
{% if bg %}<div id=bg style="background-image:url('{{bg}}')"></div>{% endif %}
{% macro c() %}<input type=hidden name=csrf value="{{session.csrf}}">{% endmacro %}
{% macro power(b,on) %}{% for a in (['restart','stop'] if on else ['start']) %}<form class=in method=post action="/bot/{{b.id}}/{{a}}">{{c()}}<button class="{{'go' if a=='start' else 'red' if a=='stop'}}">{{a|title}}</button></form>{% endfor %}{% endmacro %}
{% macro pill(on,dead) %}<span class="pill {{'up' if on}}">{{'Expired' if dead else 'Running' if on else 'Stopped'}}</span>{% endmacro %}
{% macro nav(href,label,active) %}<a href="{{href}}" class="{{'on' if active}}">{{label}}</a>{% endmacro %}
{% if g.u %}<aside><div class=logo>{{brand}}</div><div class=sec>Bots</div>{{nav('/','Dashboard',v=='home' or v in ['console','files','settings'])}}
{% if g.u.admin %}<div class=sec>Admin</div>{% for k,n in [('usage','Machine usage'),('new','Create bot'),('bots','Manage bots'),('users','Users'),('brand','Panel settings')] %}{{nav('/admin/'+k,n,v=='admin' and tab==k)}}{% endfor %}{% endif %}
<div class=sec>Account</div>{{nav('/profile','Profile',v=='profile')}}<form method=post action=/logout>{{c()}}<button>Logout</button></form></aside>{% endif %}
<div class="{{'side' if g.u}}"><main>{% for m in get_flashed_messages() %}<div class="box flash" role=status>{{m}}</div>{% endfor %}
{% if v in ['console','files','settings'] %}<div class=row style="margin-bottom:14px"><a class=btn href=/>Back</a><h1 style="margin:0">{{b.name}}</h1></div><div class=tabs>{% for k,n,u in [('console','Console',''),('files','Files','/files'),('settings','Settings','/settings')] %}{{nav('/bot/%d%s'%(b.id,u),n,tab==k)}}{% endfor %}</div>{% endif %}

{% if v=='login' %}<form class="box login" method=post>{{c()}}<h1>{{brand}}</h1><label>Username<input name=name required></label><label>Password<input name=pw type=password required></label><button class=go>Sign in</button></form>

{% elif v=='profile' %}<h1>Profile</h1><form class=box method=post>{{c()}}<h2>Change password</h2><label>Current password<input name=old type=password required></label><label>New password<input name=new type=password minlength=8 required></label><button class=go>Save password</button></form>

{% elif v=='home' %}<h1>Dashboard</h1><div class="grid stats"><div class="box stat"><span class=m>Total bots</span><b>{{bots|length}}</b></div><div class="box stat"><span class=m>Running</span><b>{{running}}</b></div><div class="box stat"><span class=m>Stopped</span><b>{{bots|length-running}}</b></div></div>
<div class=grid>{% for b in bots %}<div class=box><div class=row><h2 style="margin:0">{{b.name}}</h2><span class=push>{{pill(b.on,b.dead)}}</span></div><p class=m>{{'Node.js' if b.rt=='node' else 'Python'}} · expiry {{b.expiry or 'never'}}</p>
{% for n,u,l in [('RAM',b.mem,b.ram),('Disk',b.du,b.disk)] %}<div class=m>{{n}} {{u}} / {{l}} MB<div class=bar><i style="width:{{[100,u*100/l]|min}}%"></i></div></div>{% endfor %}
<div class=row style="margin-top:14px">{{power(b,b.on)}}<a class="btn push" href="/bot/{{b.id}}">Manage</a></div></div>{% else %}<p class=m>No bots yet.</p>{% endfor %}</div>

{% elif v=='console' %}<div class="grid stats"><div class="box stat"><span class=m>Status</span><b>{{pill(s.on,s.dead)}}</b></div><div class="box stat"><span class=m>Uptime</span><b id=up>-</b></div><div class="box stat"><span class=m>RAM (MB)</span><b><span id=mem>{{s.mem}}</span> / {{b.ram}}</b></div><div class="box stat"><span class=m>Disk (MB)</span><b><span id=du>{{s.du}}</span> / {{b.disk}}</b></div></div>
<div class=box><div class=row>{{power(b,s.on)}}<button type=button id=pause class=push>Pause</button><button type=button id=copy>Copy</button><form class=in method=post action="/bot/{{b.id}}/clear">{{c()}}<button class=red>Clear</button></form></div><pre id=log>{{log}}</pre></div>
<script>const $=id=>document.getElementById(id),l=$('log');let paused=false;const on={{s.on|tojson}};
const fmt=s=>s?Math.floor(s/3600)+'h '+Math.floor(s%3600/60)+'m':'-';$('up').textContent=fmt({{s.up}});l.scrollTop=l.scrollHeight;
$('pause').onclick=e=>{paused=!paused;e.target.textContent=paused?'Resume':'Pause'};
$('copy').onclick=e=>{const done=()=>e.target.textContent='Copied';if(navigator.clipboard)navigator.clipboard.writeText(l.textContent).then(done);else{getSelection().selectAllChildren(l);document.execCommand('copy');done()}};
setInterval(async()=>{if(paused)return;try{const r=await fetch('/bot/{{b.id}}/live',{redirect:'error'});if(!r.ok)return;const s=await r.json();if(s.on!==on)return location.reload();const end=l.scrollHeight-l.scrollTop-l.clientHeight<30;l.textContent=s.log;$('up').textContent=fmt(s.up);$('mem').textContent=s.mem;$('du').textContent=s.du;if(end)l.scrollTop=l.scrollHeight}catch(e){}},3000)</script>

{% elif v=='files' %}<div class="box row">{{nav(url_for('files',i=b.id),'Home',false)}}{% for n,p in crumbs %}<span class=m>/</span><a href="{{url_for('files',i=b.id,d=p)}}">{{n}}</a>{% endfor %}</div>
{% if text is not none %}<form class=box method=post>{{c()}}<label>File name<input name=name value="{{name}}" required></label><textarea name=text spellcheck=false>
{{text}}</textarea><div class=row style="margin-top:12px"><button class=go>Save file</button><a class=btn href="{{url_for('files',i=b.id,d=d)}}">Close</a></div></form>
{% else %}<div class=grid><form class=box method=post enctype=multipart/form-data>{{c()}}<h2>Upload</h2><div class=row><input type=file name=file multiple required><button class=go>Upload</button></div></form>
<div class=box><h2>Create</h2><form method=post class=row>{{c()}}<input name=mkdir placeholder="Folder name" required><button>New folder</button></form><p style="margin:10px 0 0"><a class=btn href="{{url_for('files',i=b.id,d=d,new=1)}}">New file</a></p></div></div>
<div class=box><input id=find placeholder="Search..." style="margin:0 0 10px">{% for isdir,n,sz in items %}<div class=file data-n="{{n|lower}}"><a href="{{url_for('files',i=b.id,d=(d+'/'+n) if d else n) if isdir else url_for('files',i=b.id,d=d,f=n)}}">{{'📁' if isdir else '📄'}} {{n}}</a>{% if not isdir %}<span class=m>{{(sz/1024)|round(1)}} KB</span><a class=btn href="{{url_for('files',i=b.id,d=d,f=n,dl=1)}}">Download</a>{% endif %}
<form class=in method=post onsubmit="const x=prompt('New name',this.old.value);if(!x)return false;this.new.value=x">{{c()}}<input type=hidden name=old value="{{n}}"><input type=hidden name=new><button>Rename</button></form><form class=in method=post onsubmit="return confirm('Delete this item?')">{{c()}}<button class=red name=delete value="{{n}}">Delete</button></form></div>{% else %}<p class=m>This folder is empty. Upload or create a file.</p>{% endfor %}</div>
<script>document.getElementById('find').oninput=e=>document.querySelectorAll('.file').forEach(x=>x.style.display=x.dataset.n.includes(e.target.value.toLowerCase())?'':'none')</script>{% endif %}

{% elif v=='settings' %}<form class=box method=post>{{c()}}<h2>General &amp; startup</h2><label>Bot name<input name=name value="{{b.name}}" maxlength=40 required></label><label>Runtime<select name=rt><option value=python>Python</option><option value=node {{'selected' if b.rt=='node'}}>Node.js</option></select></label><label>Startup file<input name=main value="{{b.main}}" required></label><button class=go>Save settings</button></form>
<div class=box><h2>Resource limits</h2><div class="grid stats">{% for n,x in [('RAM',b.ram~' MB'),('Disk',b.disk~' MB'),('CPU',b.cores~' core x '~b.pct~'%'),('Expiry',b.expiry or 'never')] %}<div class=stat><span class=m>{{n}}</span><b>{{x}}</b></div>{% endfor %}</div>{% if g.u.admin %}<a class=btn href="/admin/bots?edit={{b.id}}">Edit limits</a>{% endif %}</div>
{% if g.u.admin %}<div class=box style="border-color:var(--no)"><h2 class=red>Danger zone</h2><p class=m>The bot and all its files will be permanently deleted.</p><form method=post action="/bot/{{b.id}}/delete" onsubmit="return confirm('Delete this bot and its files?')">{{c()}}<button class=red>Delete bot</button></form></div>{% endif %}

{% elif tab=='users' %}<h1>Users</h1><form class=box method=post action=/admin>{{c()}}<h2>New user</h2><input type=hidden name=do value=user><label>Username<input name=name required></label><label>Password<input name=pw type=password minlength=8 required></label><button class=go>Add user</button></form><div class=box><h2>All users</h2>{% for u in users %}<div class=file><span style="margin-right:auto">{{u.name}}</span><span class=m>{{bots|selectattr('owner','equalto',u.id)|list|length}} bots</span><span class="pill {{'up' if u.admin}}">{{'Admin' if u.admin else 'User'}}</span></div>{% endfor %}</div>

{% elif tab=='brand' %}<h1>Panel settings</h1><form class=box method=post action=/admin>{{c()}}<input type=hidden name=do value=brand><label>Brand name<input name=brand value="{{brand}}" required></label><label>Theme color<input type=color name=accent value="{{accent}}"></label><label>Background image link<input type=url name=bg value="{{bg}}" placeholder="https://i.imgur.com/yourimage.jpg"></label><button class=go>Save settings</button></form>

{% elif tab=='new' or (tab=='bots' and e) %}<h1>{{'Edit bot' if e else 'Create bot'}}</h1><form class=box method=post action=/admin>{{c()}}<input type=hidden name=do value="{{'edit' if e else 'bot'}}"><input type=hidden name=id value="{{e.id if e}}">
<div class=grid><label>Bot name<input name=name value="{{e.name if e}}" required></label><label>Assign to user<select name=owner>{% for u in users %}<option value={{u.id}} {{'selected' if e and e.owner==u.id}}>{{u.name}}</option>{% endfor %}</select></label>
{% if not e %}<label>Runtime<select name=rt onchange="this.form.main.value=this.value=='node'?'index.js':'main.py'"><option value=python>Python</option><option value=node>Node.js</option></select></label>{% endif %}
<label>Startup file<input name=main value="{{e.main if e else 'main.py'}}" required></label><label>RAM (MB)<input type=number name=ram min=64 value={{e.ram if e else 256}}></label><label>Disk (MB)<input type=number name=disk min=100 value={{e.disk if e else 1024}}></label><label>CPU cores<input type=number name=cores min=1 max={{cores}} value={{e.cores if e else 1}}></label><label>CPU % per core<input type=number name=pct min=1 max=100 value={{e.pct if e else 50}}></label><label>Expiry (empty = never)<input type=date name=expiry value="{{e.expiry if e}}"></label></div><button class=go>{{'Save bot' if e else 'Create bot'}}</button></form>

{% elif tab=='bots' %}<h1>Manage bots</h1><div class=box><a class="btn go" href=/admin/new>Create bot</a>{% for x in bots %}<div class=file><a href="/bot/{{x.id}}">{{x.name}}</a><span class=m>{{x.ram}} MB · {{x.expiry or 'never'}}</span><a class=btn href="/admin/bots?edit={{x.id}}">Edit limits</a></div>{% else %}<p class=m>No bots yet.</p>{% endfor %}</div>

{% else %}<h1>Machine usage</h1><div class=grid>{% for n,val,p in stats %}<div class="box stat"><span class=m>{{n}}</span><b>{{val}}</b>{% if p %}<div class=bar><i style="width:{{p}}%"></i></div>{% endif %}</div>{% endfor %}</div>{% endif %}</main></div>
<script>(()=>{
const S='button,.btn,aside a,.tabs a';
document.addEventListener('click',e=>{
  const el=e.target.closest(S); if(!el)return;
  el.classList.remove('glow'); void el.offsetWidth; el.classList.add('glow');
  const b=el.getBoundingClientRect(),d=Math.max(b.width,b.height),x=document.createElement('span');
  x.className='ripple';
  x.style.cssText=`width:${d}px;height:${d}px;left:${(e.clientX?e.clientX-b.left:b.width/2)-d/2}px;top:${(e.clientY?e.clientY-b.top:b.height/2)-d/2}px`;
  el.appendChild(x); setTimeout(()=>x.remove(),600);
  if(el.tagName==='A'&&!e.ctrlKey&&!e.metaKey&&!e.shiftKey&&!el.href.includes('dl=1')){e.preventDefault();setTimeout(()=>location.href=el.href,350)}
});
document.addEventListener('submit',e=>{
  if(e.defaultPrevented)return;
  e.preventDefault(); const f=e.target,s=e.submitter;
  if(f.dataset.busy)return; f.dataset.busy=1;
  if(s&&s.name){const h=document.createElement('input');h.type='hidden';h.name=s.name;h.value=s.value;f.appendChild(h)}
  setTimeout(()=>HTMLFormElement.prototype.submit.call(f),350);
});
addEventListener('pageshow',e=>{if(e.persisted)location.reload()});
})()</script>'''

if __name__=='__main__':
    from waitress import serve
    threading.Thread(target=watch,daemon=True).start()
    serve(app,host=os.environ.get('HOST','0.0.0.0'),port=int(os.environ.get('PORT',8080)))
PYEOF

FRESH=1; [ -f $APP/data/panel.db ] && FRESH=0
cat > /etc/systemd/system/bnpanel.service <<EOF
[Unit]
Description=BusterNodes Bot Panel
After=network-online.target
[Service]
Environment="HOST=$HOST" "PORT=$PORT" "ADMIN_USER=$ADMIN_USER" "ADMIN_PASS=$ADMIN_PASS"
ExecStart=$APP/venv/bin/python $APP/app.py
Restart=always
[Install]
WantedBy=multi-user.target
EOF
chmod 600 /etc/systemd/system/bnpanel.service
systemctl daemon-reload
systemctl enable -q bnpanel
systemctl restart bnpanel
sleep 3
systemctl is-active -q bnpanel || { echo "Panel failed to start: journalctl -u bnpanel -n 30"; exit 1; }
if [ -n "$BACKGROUND" ]; then
  $APP/venv/bin/python - "$BACKGROUND" <<'BGEOF'
import re, sqlite3, sys
u = sys.argv[1]
if re.fullmatch(r'https?://[^\s"\'()<>\\]+', u):
    c = sqlite3.connect('/opt/bnpanel/data/panel.db', timeout=10)
    with c: c.execute("insert or replace into conf values('bg',?)", (u,))
    c.close()
else:
    print('Invalid BACKGROUND link, skipped')
BGEOF
fi
IP=$(curl -4 -s --max-time 5 https://api.ipify.org || hostname -I | awk '{print $1}')

echo
if [ $HOST = 127.0.0.1 ]; then echo "PANEL LINK: your Cloudflare domain (local: http://localhost:$PORT)"; else echo "PANEL LINK: http://$IP:$PORT"; fi
if [ $FRESH = 1 ]; then
  echo "Admin user: $ADMIN_USER"
  echo "Admin pass: $ADMIN_PASS"
else
  echo "Admin login unchanged (your data is safe)"
fi
