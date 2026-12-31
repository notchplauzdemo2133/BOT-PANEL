#!/usr/bin/env bash
# BusterNodes Bot Host - single file installer (Ubuntu 22.04+ / Debian 12+)
set -e
[ "$(id -u)" = 0 ] || { echo "Root se chalao: sudo bash install.sh"; exit 1; }
[ -d /run/systemd/system ] || { echo "systemd wala VPS chahiye"; exit 1; }
APP=/opt/bnpanel; PORT=${PORT:-8080}
ADMIN_USER=${ADMIN_USER:-admin}; ADMIN_PASS=${ADMIN_PASS:-admin}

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
import os, re, time, shutil, sqlite3, secrets, threading, subprocess as sp
from datetime import date
from functools import wraps
import psutil
from flask import Flask, request, session, redirect, abort, flash, render_template_string, g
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
        flash('Pehle default password badlo'); return redirect('/profile')
def auth(admin=False):
    def deco(f):
        @wraps(f)
        def w(*a,**k):
            if not g.u: return redirect('/login')
            if admin and not g.u['admin']: abort(403)
            return f(*a,**k)
        return w
    return deco
def page(v,**k):
    brand=one("select v from conf where k='brand'")
    return render_template_string(T,v=v,brand=brand['v'] if brand else 'BusterNodes Bot Host',**k)
def mybot(i):
    b=one('select * from bots where id=?',i)
    if not b or not (g.u['admin'] or b['owner']==g.u['id']): abort(404)
    return b

fails={}
@app.route('/login',methods=['GET','POST'])
def login():
    if request.method=='POST':
        ip=request.remote_addr; n,t=fails.get(ip,(0,0))
        if n>=5 and time.time()-t<300: flash('Bahut try ho gaye, 5 minute ruko')
        else:
            u=one('select * from users where name=?',request.form['name'])
            if u and cp(u['pw'],request.form['pw']):
                fails.pop(ip,None); session.clear(); session['uid']=u['id']; return redirect('/')
            fails[ip]=(n+1,time.time()); flash('Username ya password galat hai')
    return page('login')
@app.route('/logout',methods=['POST'])
def logout():
    session.clear(); return redirect('/login')
@app.route('/profile',methods=['GET','POST'])
@auth()
def profile():
    if request.method=='POST':
        f=request.form
        if not cp(g.u['pw'],f['old']): flash('Current password galat hai')
        elif len(f['new'])<8: flash('Naya password kam se kam 8 characters ka rakho')
        else:
            q('update users set pw=?,must=0 where id=?',hp(f['new']),g.u['id']); flash('Password badal gaya'); return redirect('/')
    return page('profile')

@app.route('/')
@auth()
def home():
    rows=q('select * from bots') if g.u['admin'] else q('select * from bots where owner=?',g.u['id'])
    bots=[]
    for b in rows:
        m=run('systemctl','show',f'bnbot{b["id"]}','-p','MemoryCurrent','--value')
        bots.append(dict(b,on=active(b['id']),dead=expired(b),du=used(b['id']),mem=int(m)//1048576 if m.isdigit() and len(m)<15 else 0))
    return page('home',bots=bots)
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
    if act in ('stop','restart'): stop(i); q('update bots set want=0 where id=?',i)
    if act in ('start','restart'):
        if expired(b): flash('Bot expire ho gaya hai, admin se renew karwao')
        elif used(i)>b['disk']: flash('Disk limit full hai, files delete karo')
        else: q('update bots set want=1 where id=?',i); start(b)
    return redirect(request.referrer or '/')

def fopen(i,name,flags):
    # O_NOFOLLOW: bot ke banaye symlink se root files touch na ho
    if not name or name!=os.path.basename(name) or name in ('.','..'): abort(400)
    try: return os.open(f'{bdir(i)}/{name}',flags|os.O_NOFOLLOW|os.O_NONBLOCK,0o600)
    except OSError: abort(400)
def save(b,name,data):
    if used(b['id'])+len(data)//1048576>b['disk']: flash('Disk limit se bada hai'); return
    fd=fopen(b['id'],name,os.O_WRONLY|os.O_CREAT)
    u=run('id','-u',f'bnb{b["id"]}')
    with os.fdopen(fd,'wb') as f:
        f.truncate(0); f.write(data); os.fchown(f.fileno(),int(u),-1)
    flash(name+' save ho gayi')
@app.route('/bot/<int:i>',methods=['GET','POST'])
@auth()
def manage(i):
    b=mybot(i)
    if request.method=='POST':
        up=request.files.get('file')
        if up and up.filename: save(b,os.path.basename(up.filename),up.read())
        elif request.form.get('delete'):
            try: os.remove(f'{bdir(i)}/{os.path.basename(request.form["delete"])}')
            except OSError: flash('Delete nahi hui')
        elif request.form.get('name'): save(b,request.form['name'],request.form['text'].replace('\r\n','\n').encode())
        return redirect(f'/bot/{i}')
    files=sorted(e.name for e in os.scandir(bdir(i)) if e.is_file(follow_symlinks=False))
    name=request.args.get('f',''); text=''
    if name in files:
        with os.fdopen(fopen(i,name,os.O_RDONLY),'rb') as f: text=f.read(200000).decode('utf-8','replace')
    log=''
    if os.path.exists(blog(i)):
        with open(blog(i),'rb') as f:
            f.seek(max(0,os.path.getsize(blog(i))-8000)); log=f.read().decode('utf-8','replace')
    return page('manage',b=b,files=files,name=name,text=text,log=log)

@app.route('/admin',methods=['GET','POST'])
@auth(True)
def admin():
    f=request.form
    if request.method=='POST':
        do=f['do']
        if do=='user':
            if not re.fullmatch(r'\w{3,20}',f['name']) or len(f['pw'])<8: flash('Username 3-20 letters, password 8+ characters')
            elif one('select 1 from users where name=?',f['name']): flash('Ye username pehle se hai')
            else: q('insert into users(name,pw,admin,must) values(?,?,0,0)',f['name'],hp(f['pw'])); flash('User ban gaya')
        elif do=='brand': q("insert or replace into conf values('brand',?)",f['brand']); flash('Settings save ho gayi')
        else:
            try:
                lim=[max(1,int(f[k])) for k in ('ram','disk','cores','pct')]
                lim[2]=min(lim[2],os.cpu_count()); lim[3]=min(lim[3],100)
                main=f['main']; assert re.fullmatch(r'\w[\w.\-]*',main)
                exp=date.fromisoformat(f['expiry']).isoformat() if f['expiry'] else ''
                vals=(f['name'][:40],int(f['owner']),main,*lim,exp)
            except (ValueError,AssertionError): flash('Form ki values check karo'); return redirect('/admin')
            if do=='edit':
                i=int(f['id']); was=active(i); stop(i)
                q('update bots set name=?,owner=?,main=?,ram=?,disk=?,cores=?,pct=?,expiry=? where id=?',*vals,i)
                if was: start(one('select * from bots where id=?',i))
                flash('Bot update ho gaya')
            else:
                c=connect()
                with c: i=c.execute('insert into bots(name,owner,main,ram,disk,cores,pct,expiry,rt) values(?,?,?,?,?,?,?,?,?)',
                  (*vals,'node' if f['rt']=='node' else 'python')).lastrowid
                c.close()
                run('useradd','-r','-M','-s','/usr/sbin/nologin',f'bnb{i}')
                os.makedirs(bdir(i),mode=0o700,exist_ok=True); shutil.chown(bdir(i),f'bnb{i}')
                flash('Bot ban gaya, ab files upload karo'); return redirect(f'/bot/{i}')
        return redirect('/admin')
    m=psutil.virtual_memory(); d=psutil.disk_usage('/')
    stats=[('CPU',f'{psutil.cpu_percent(.3)}%',psutil.cpu_percent()),('CPU cores',os.cpu_count(),0),
      ('RAM',f'{m.used/2**30:.1f} / {m.total/2**30:.1f} GB',m.percent),('Disk',f'{d.used/2**30:.0f} / {d.total/2**30:.0f} GB',d.percent)]
    edit=one('select * from bots where id=?',request.args.get('edit'))
    return page('admin',stats=stats,users=q('select * from users'),e=edit,cores=os.cpu_count())

T='''<!doctype html><meta charset=utf-8><meta name=viewport content="width=device-width,initial-scale=1"><title>{{brand}}</title>
<style>
:root{--bg:#0e0f11;--s:#17191c;--s2:#202327;--l:#2e3237;--t:#eceef0;--m:#959ba3}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--t);font:15px/1.5 system-ui,sans-serif}
nav{display:flex;flex-wrap:wrap;gap:8px;align-items:center;padding:12px 16px;background:var(--s);border-bottom:1px solid var(--l);position:sticky;top:0}
nav b{margin-right:auto;font-size:17px}main{max-width:1000px;margin:auto;padding:16px}
a{color:var(--t)}h2{font-size:18px;margin:20px 0 10px}
.grid{display:grid;gap:12px;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr))}
.box{background:var(--s);border:1px solid var(--l);border-radius:14px;padding:16px;min-width:0}
label{display:block;color:var(--m);font-size:13px;margin-bottom:8px}
input,select,textarea{display:block;width:100%;padding:10px;margin-top:3px;background:var(--bg);color:var(--t);border:1px solid var(--l);border-radius:8px;font:inherit}
textarea{height:300px;font:13px monospace}
button,.btn{display:inline-block;padding:8px 14px;border-radius:8px;border:1px solid var(--l);background:var(--s2);color:var(--t);font:inherit;text-decoration:none;cursor:pointer;transition:.15s}
button:hover,.btn:hover{border-color:var(--m)}.go{background:var(--t);color:var(--bg)}
:focus-visible{outline:2px solid var(--t);outline-offset:2px}
form.in{display:inline}.row{display:flex;flex-wrap:wrap;gap:6px;margin-top:10px}
.m{color:var(--m)}.bar{height:5px;background:var(--l);border-radius:9px;margin:4px 0 10px}.bar i{display:block;height:100%;border-radius:9px;background:var(--t);max-width:100%}
.msg{border-left:3px solid var(--t)}pre{max-height:300px;overflow:auto;white-space:pre-wrap;word-break:break-word;font-size:12px}
.login{max-width:360px;margin:12vh auto}
</style>
{% macro c() %}<input type=hidden name=csrf value="{{session.csrf}}">{% endmacro %}
{% if g.u %}<nav><b>{{brand}}</b><a class=btn href=/>Dashboard</a>{% if g.u.admin %}<a class=btn href=/admin>Admin</a>{% endif %}<a class=btn href=/profile>Profile</a><form class=in method=post action=/logout>{{c()}}<button>Logout</button></form></nav>{% endif %}
<main>{% for m in get_flashed_messages() %}<p class="box msg">{{m}}</p>{% endfor %}
{% if v=='login' %}<form class="box login" method=post>{{c()}}<h2>{{brand}}</h2><label>Username<input name=name required></label><label>Password<input name=pw type=password required></label><button class=go>Sign in</button></form>
{% elif v=='profile' %}<form class="box login" method=post>{{c()}}<h2>Password badlo</h2><label>Current password<input name=old type=password required></label><label>New password<input name=new type=password minlength=8 required></label><button class=go>Save password</button></form>
{% elif v=='home' %}<h2>Your bots</h2><div class=grid>{% for b in bots %}<div class=box><b>{{b.name}}</b> <span class=m>{{'Node.js' if b.rt=='node' else 'Python'}}, {{'Expired' if b.dead else 'Running' if b.on else 'Stopped'}}</span>
<div>RAM {{b.mem}} / {{b.ram}} MB</div><div class=bar><i style="width:{{b.mem*100/b.ram}}%"></i></div>
<div>Disk {{b.du}} / {{b.disk}} MB</div><div class=bar><i style="width:{{b.du*100/b.disk}}%"></i></div>
<div class=m>CPU {{b.cores}} core x {{b.pct}}%. Expiry: {{b.expiry or 'never'}}</div>
<div class=row>{% for a in (['restart','stop'] if b.on else ['start']) %}<form class=in method=post action="/bot/{{b.id}}/{{a}}">{{c()}}<button>{{a|title}}</button></form>{% endfor %}<a class=btn href="/bot/{{b.id}}">Manage</a>
{% if g.u.admin %}<a class=btn href="/admin?edit={{b.id}}">Edit</a><form class=in method=post action="/bot/{{b.id}}/delete" onsubmit="return confirm('Bot aur files delete karein?')">{{c()}}<button>Delete</button></form>{% endif %}</div></div>
{% else %}<p class=m>Abhi koi bot nahi hai. Admin page se banao.</p>{% endfor %}</div>
{% elif v=='manage' %}<h2>{{b.name}}</h2><div class=grid><div class=box><b>Files</b>{% for f in files %}<div class=row><a href="?f={{f|urlencode}}">{{f}}</a><form class=in method=post>{{c()}}<button name=delete value="{{f}}">Delete</button></form></div>{% endfor %}
<form method=post enctype=multipart/form-data class=row>{{c()}}<input type=file name=file required><button>Upload file</button></form></div>
<form class=box method=post>{{c()}}<label>File name<input name=name value="{{name or b.main}}" required></label><textarea name=text spellcheck=false>{{text}}</textarea><div class=row><button class=go>Save file</button></div></form></div>
<h2>Console log</h2><div class=box><pre>{{log or 'Start karne par logs yahan aayenge.'}}</pre><a class=btn href="/bot/{{b.id}}">Refresh</a></div>
{% else %}<div class=grid>{% for n,val,p in stats %}<div class=box><span class=m>{{n}}</span><h2>{{val}}</h2>{% if p %}<div class=bar><i style="width:{{p}}%"></i></div>{% endif %}</div>{% endfor %}</div>
<h2>{{'Edit bot' if e else 'Create bot'}}</h2><form class=box method=post action=/admin>{{c()}}<input type=hidden name=do value="{{'edit' if e else 'bot'}}"><input type=hidden name=id value="{{e.id if e}}">
<div class=grid><label>Bot name<input name=name value="{{e.name if e}}" required></label><label>Assign to user<select name=owner>{% for u in users %}<option value={{u.id}} {{'selected' if e and e.owner==u.id}}>{{u.name}}</option>{% endfor %}</select></label>
{% if not e %}<label>Runtime<select name=rt onchange="this.form.main.value=this.value=='node'?'index.js':'main.py'"><option value=python>Python</option><option value=node>Node.js</option></select></label>{% endif %}
<label>Startup file<input name=main value="{{e.main if e else 'main.py'}}" required></label><label>RAM (MB)<input type=number name=ram min=64 value={{e.ram if e else 256}}></label><label>Disk (MB)<input type=number name=disk min=100 value={{e.disk if e else 1024}}></label>
<label>CPU cores<input type=number name=cores min=1 max={{cores}} value={{e.cores if e else 1}}></label><label>CPU % per core<input type=number name=pct min=1 max=100 value={{e.pct if e else 50}}></label><label>Expiry date (khali = never)<input type=date name=expiry value="{{e.expiry if e}}"></label></div><button class=go>{{'Save bot' if e else 'Create bot'}}</button></form>
<div class=grid><form class=box method=post>{{c()}}<h2>Add user</h2><input type=hidden name=do value=user><label>Username<input name=name required></label><label>Password<input name=pw type=password minlength=8 required></label><button>Add user</button><p class=m>Users: {{users|map(attribute='name')|join(', ')}}</p></form>
<form class=box method=post>{{c()}}<h2>Panel branding</h2><input type=hidden name=do value=brand><label>Brand name<input name=brand value="{{brand}}" required></label><button>Save settings</button></form></div>{% endif %}</main>'''

if __name__=='__main__':
    from waitress import serve
    threading.Thread(target=watch,daemon=True).start()
    serve(app,host='0.0.0.0',port=int(os.environ.get('PORT',8080)))
PYEOF

FRESH=1; [ -f $APP/data/panel.db ] && FRESH=0
cat > /etc/systemd/system/bnpanel.service <<EOF
[Unit]
Description=BusterNodes Bot Panel
After=network-online.target
[Service]
Environment="PORT=$PORT" "ADMIN_USER=$ADMIN_USER" "ADMIN_PASS=$ADMIN_PASS"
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
systemctl is-active -q bnpanel || { echo "Panel start nahi hua: journalctl -u bnpanel -n 30"; exit 1; }
IP=$(curl -4 -s --max-time 5 https://api.ipify.org || hostname -I | awk '{print $1}')

echo
echo "PANEL LINK: http://$IP:$PORT"
if [ $FRESH = 1 ]; then
  echo "Admin user: $ADMIN_USER"
  echo "Admin pass: $ADMIN_PASS"
else
  echo "Admin user/pass: pehle wale hi hain (data safe hai)"
fi
