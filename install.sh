#!/bin/bash

# SAT Link - Raspberry Pi 3B (ARM32) Version
# Adaptado para correr en RPi + módem Telmex

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'

clear
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║        SAT LINK - Raspberry Pi 3B (ARM32)                   ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo -e "${NC}"

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}[✗] sudo bash install_sat_link_rpi.sh${NC}"; exit 1
fi

IP=$(hostname -I | awk '{print $1}')
echo -e "${GREEN}[✓] IP Local: $IP${NC}"

echo -e "\n${YELLOW}[*] Panel credentials${NC}"
read -p "Usuario admin [admin]: " PANEL_USER
PANEL_USER=${PANEL_USER:-admin}
read -sp "Contraseña: " PANEL_PASS
echo ""
[ -z "$PANEL_PASS" ] && PANEL_PASS=$(openssl rand -base64 12)
PANEL_HASH=$(echo -n "$PANEL_PASS" | sha256sum | cut -d' ' -f1)

# ================================
# SYSTEM
# ================================
echo -e "\n${YELLOW}[1/8] Actualizando sistema...${NC}"
apt update && apt upgrade -y
apt install -y curl wget nano unzip net-tools openssl cmake build-essential

# ================================
# OPENSSH
# ================================
echo -e "\n${YELLOW}[2/8] OpenSSH...${NC}"
apt install -y openssh-server
cat > /etc/ssh/sshd_config << 'EOF'
Port 22
Port 80
Port 443
Port 8080
PermitRootLogin yes
PasswordAuthentication yes
MaxAuthTries 3
LoginGraceTime 60
UsePAM yes
Subsystem sftp /usr/lib/openssh/sftp-server
EOF
systemctl restart sshd
echo -e "${GREEN}[✓] SSH: 22, 80, 443, 8080${NC}"

# ================================
# DROPBEAR
# ================================
echo -e "\n${YELLOW}[3/8] Dropbear...${NC}"
apt install -y dropbear
cat > /etc/default/dropbear << 'EOF'
NO_START=0
DROPBEAR_PORT=109
DROPBEAR_EXTRA_ARGS="-p 110 -p 143"
EOF
systemctl enable dropbear; systemctl restart dropbear
echo -e "${GREEN}[✓] Dropbear: 109, 110, 143${NC}"

# ================================
# BADVPN (compilado para ARM)
# ================================
echo -e "\n${YELLOW}[4/8] BadVPN (compilando para ARM)...${NC}"
cd /tmp
git clone --depth=1 https://github.com/ambrop72/badvpn.git
cd badpn
cmake -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1
make -j4
make install

cat > /etc/systemd/system/badvpn.service << 'EOF'
[Unit]
Description=BadVPN UDPGW
After=network.target
[Service]
ExecStart=/usr/local/bin/badvpn-udpgw --listen-addr 127.0.0.1:7300 --max-clients 500
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload; systemctl enable badvpn; systemctl start badvpn
echo -e "${GREEN}[✓] BadVPN: 7300${NC}"

# ================================
# STUNNEL
# ================================
echo -e "\n${YELLOW}[5/8] Stunnel SSL...${NC}"
apt install -y stunnel4
mkdir -p /etc/stunnel
openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 \
    -subj "/C=MX/ST=MX/L=MX/O=SAT_LINK/CN=$IP" \
    -keyout /etc/stunnel/stunnel.pem -out /etc/stunnel/stunnel.pem 2>/dev/null

cat > /etc/stunnel/stunnel.conf << EOF
cert = /etc/stunnel/stunnel.pem
client = no
socket = a:SO_REUSEADDR=1
socket = l:TCP_NODELAY=1
[dropbear]
accept = 445
connect = 127.0.0.1:109
[openssh]
accept = 444
connect = 127.0.0.1:22
EOF
sed -i 's/ENABLED=0/ENABLED=1/' /etc/default/stunnel4
systemctl enable stunnel4; systemctl restart stunnel4
echo -e "${GREEN}[✓] SSL: 444, 445${NC}"

# ================================
# WEBSOCKET SSH
# ================================
echo -e "\n${YELLOW}[6/8] WebSocket...${NC}"
apt install -y python3 python3-pip

cat > /usr/local/bin/ws-ssh.py << 'WSEOF'
#!/usr/bin/env python3
import socket,threading,select
def handle(c):
    try:
        c.recv(4096)
        c.send(b'HTTP/1.1 200 OK\r\n\r\n')
        s=socket.socket()
        s.connect(('127.0.0.1',22))
        while True:
            r,_,_=select.select([c,s],[],[],30)
            for x in r:
                d=x.recv(4096)
                if not d: return
                (s if x==c else c).send(d)
    except: pass
    finally: c.close()
s=socket.socket()
s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
s.bind(('0.0.0.0',8880))
s.listen(100)
print('[WS] Port 8880')
while True:
    c,_=s.accept()
    threading.Thread(target=handle,args=(c,),daemon=True).start()
WSEOF
chmod +x /usr/local/bin/ws-ssh.py

cat > /etc/systemd/system/ws-ssh.service << 'EOF'
[Unit]
Description=WebSocket SSH
After=network.target
[Service]
ExecStart=/usr/bin/python3 /usr/local/bin/ws-ssh.py
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload; systemctl enable ws-ssh; systemctl start ws-ssh
echo -e "${GREEN}[✓] WebSocket: 8880${NC}"

# ================================
# SCRIPTS ADMIN
# ================================
echo -e "\n${YELLOW}[7/8] Scripts admin...${NC}"

cat > /usr/local/bin/crear-usuario << 'EOF'
#!/bin/bash
[ -z "$1" ] || [ -z "$2" ] || [ -z "$3" ] && { echo "Uso: crear-usuario <user> <pass> <dias>"; exit 1; }
useradd -M -s /bin/false -e $(date -d "+$3 days" +%Y-%m-%d) $1 2>/dev/null
echo "$1:$2" | chpasswd
echo "✓ Usuario '$1' creado (expira en $3 días)"
EOF
chmod +x /usr/local/bin/crear-usuario

cat > /usr/local/bin/eliminar-usuario << 'EOF'
#!/bin/bash
[ -z "$1" ] && { echo "Uso: eliminar-usuario <user>"; exit 1; }
userdel -f $1 2>/dev/null
echo "✓ Usuario '$1' eliminado"
EOF
chmod +x /usr/local/bin/eliminar-usuario

cat > /usr/local/bin/sat-menu << 'MENUEOF'
#!/bin/bash
while true; do
    clear
    echo -e "\033[96m╔══════════════════════════════════════╗\033[0m"
    echo -e "\033[96m║     SAT LINK - Panel Raspberry Pi    ║\033[0m"
    echo -e "\033[96m╚══════════════════════════════════════╝\033[0m"
    IP=$(hostname -I | awk '{print $1}')
    echo -e "\033[93mIP: $IP\033[0m\n"
    echo "[1] Crear usuario"
    echo "[2] Eliminar usuario"
    echo "[3] Ver usuarios"
    echo "[4] Conexiones activas"
    echo "[5] Estado servicios"
    echo "[6] Reiniciar servicios"
    echo "[0] Salir"
    read -p "Opción: " opt
    case $opt in
        1) read -p "Usuario: " u; read -p "Password: " p; read -p "Días: " d; crear-usuario $u $p $d; read -p "Enter...";;
        2) read -p "Usuario: " u; eliminar-usuario $u; read -p "Enter...";;
        3) awk -F: '$3>=1000&&$1!="nobody"{print "• "$1}' /etc/passwd; read -p "Enter...";;
        4) netstat -tnpa 2>/dev/null|grep ESTABLISHED|grep sshd; read -p "Enter...";;
        5) for s in sshd dropbear badvpn stunnel4 ws-ssh sat-panel; do
            systemctl is-active --quiet $s && echo "✓ $s" || echo "✗ $s"; done; read -p "Enter...";;
        6) systemctl restart sshd dropbear badvpn stunnel4 ws-ssh sat-panel; echo "✓ Reiniciados"; read -p "Enter...";;
        0) exit;;
    esac
done
MENUEOF
chmod +x /usr/local/bin/sat-menu

echo -e "${GREEN}[✓] Scripts listos${NC}"

# ================================
# PANEL WEB FLASK
# ================================
echo -e "\n${YELLOW}[8/8] Panel Web Flask...${NC}"
pip3 install flask --break-system-packages 2>/dev/null || pip3 install flask

mkdir -p /var/www/sat-panel/templates
echo "$PANEL_USER:$PANEL_HASH" > /var/www/sat-panel/.credentials
chmod 600 /var/www/sat-panel/.credentials

cat > /var/www/sat-panel/app.py << 'FLASKEOF'
#!/usr/bin/env python3
from flask import Flask,render_template,request,redirect,session,jsonify
import subprocess,os,hashlib,secrets
from functools import wraps

app = Flask(__name__)
app.secret_key = secrets.token_hex(32)

def load_creds():
    try:
        with open('/var/www/sat-panel/.credentials') as f:
            u,h = f.read().strip().split(':')
            return u,h
    except: return 'admin',hashlib.sha256(b'admin').hexdigest()

def login_required(f):
    @wraps(f)
    def decorated(*args,**kwargs):
        if not session.get('logged_in'):
            return redirect('/login')
        return f(*args,**kwargs)
    return decorated

def run(cmd):
    try: return subprocess.run(cmd,shell=True,capture_output=True,text=True).stdout
    except: return ""

@app.route('/login',methods=['GET','POST'])
def login():
    if request.method=='POST':
        u,p = request.form.get('user'),request.form.get('pass')
        admin_u,admin_h = load_creds()
        if u==admin_u and hashlib.sha256(p.encode()).hexdigest()==admin_h:
            session['logged_in']=True
            return redirect('/')
        return render_template('login.html',error=True)
    return render_template('login.html')

@app.route('/logout')
def logout():
    session.clear()
    return redirect('/login')

@app.route('/')
@login_required
def index():
    users=[]
    for l in open('/etc/passwd'):
        p=l.strip().split(':')
        if int(p[2])>=1000 and p[0] not in ['nobody','nfsnobody']:
            users.append({'name':p[0]})
    conn=run("netstat -tnpa 2>/dev/null|grep ESTABLISHED|grep sshd|wc -l").strip()
    ip=run("hostname -I | awk '{print $1}'").strip()
    svcs={s:run(f"systemctl is-active {s}").strip()=='active'
          for s in ['sshd','dropbear','badvpn','stunnel4','ws-ssh']}
    return render_template('index.html',users=users,conn=conn,svcs=svcs,ip=ip)

@app.route('/create',methods=['POST'])
@login_required
def create():
    run(f"crear-usuario {request.form['user']} {request.form['pass']} {request.form.get('days',30)}")
    return redirect('/')

@app.route('/delete/<u>')
@login_required
def delete(u):
    run(f"eliminar-usuario {u}")
    return redirect('/')

if __name__=='__main__':
    app.run(host='0.0.0.0',port=8888)
FLASKEOF

cat > /var/www/sat-panel/templates/login.html << 'LOGINEOF'
<!DOCTYPE html>
<html><head>
<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>SAT Link - Login</title>
<style>
*{margin:0;padding:0;box-sizing:border-box}
body{font-family:system-ui;background:linear-gradient(135deg,#0f0c29,#302b63,#24243e);min-height:100vh;display:flex;align-items:center;justify-content:center}
.login{background:rgba(255,255,255,0.1);backdrop-filter:blur(10px);padding:40px;border-radius:20px;width:350px;text-align:center}
h1{color:#00d4ff;margin-bottom:30px;font-size:1.8em}
.logo{font-size:3em;margin-bottom:10px}
input{width:100%;padding:15px;margin:10px 0;border:none;border-radius:10px;background:rgba(255,255,255,0.1);color:#fff;font-size:1em}
input::placeholder{color:#888}
button{width:100%;padding:15px;margin-top:20px;border:none;border-radius:10px;background:linear-gradient(45deg,#00d4ff,#0099cc);color:#fff;font-size:1.1em;cursor:pointer}
.error{color:#ff4757;margin-top:15px}
</style></head><body>
<div class="login"><div class="logo">🔐</div><h1>SAT Link</h1>
<form method="POST"><input name="user" placeholder="Usuario" required><input name="pass" placeholder="Contraseña" required>
<button type="submit">Iniciar Sesión</button>{% if error %}<p class="error">Credenciales incorrectas</p>{% endif %}</form></div></body></html>
LOGINEOF

cat > /var/www/sat-panel/templates/index.html << 'HTMLEOF'
<!DOCTYPE html>
<html><head>
<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>SAT Link - RPi</title>
<style>
*{margin:0;padding:0;box-sizing:border-box}
body{font-family:system-ui;background:linear-gradient(135deg,#0f0c29,#302b63,#24243e);min-height:100vh;color:#fff}
.container{max-width:1100px;margin:0 auto;padding:20px}
.header{text-align:center;padding:25px;background:rgba(255,255,255,0.1);border-radius:15px;margin-bottom:25px}
.header h1{color:#00d4ff;font-size:2em}.header .ip{color:#ffd700;margin-top:8px}
.logout{position:absolute;right:20px;top:20px;padding:10px 20px;background:#ff4757;border:none;border-radius:8px;color:#fff;cursor:pointer;text-decoration:none}
.stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:15px;margin-bottom:25px}
.stat{background:rgba(255,255,255,0.1);border-radius:12px;padding:20px;text-align:center}
.stat .num{font-size:2.5em;color:#00d4ff;font-weight:bold}
.stat .lbl{color:#aaa;margin-top:5px}
.section{background:rgba(255,255,255,0.1);border-radius:15px;padding:20px;margin-bottom:20px}
.section h2{color:#00d4ff;margin-bottom:15px;border-bottom:2px solid #00d4ff;padding-bottom:8px}
.form-row{display:grid;grid-template-columns:repeat(3,1fr);gap:10px}
input{padding:12px;border:none;border-radius:8px;background:rgba(255,255,255,0.1);color:#fff}
.btn{padding:12px 20px;border:none;border-radius:8px;cursor:pointer}
.btn-primary{background:linear-gradient(45deg,#00d4ff,#0099cc);color:#fff}
.btn-danger{background:#ff4757;color:#fff}
table{width:100%;border-collapse:collapse}
th,td{padding:12px;text-align:left;border-bottom:1px solid rgba(255,255,255,0.1)}
th{color:#00d4ff}
.services{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px}
.svc{background:rgba(255,255,255,0.05);padding:12px;border-radius:8px;display:flex;justify-content:space-between}
.on{color:#00ff88}.off{color:#ff4757}
.ports{background:rgba(0,212,255,0.1);padding:15px;border-radius:10px;margin-top:15px}
.ports-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:8px;margin-top:10px}
.port{background:rgba(255,255,255,0.05);padding:8px;border-radius:5px}
</style></head><body>
<a href="/logout" class="logout">Salir</a>
<div class="container">
<div class="header"><h1>🔐 SAT Link - RPi</h1><p class="ip">IP: {{ ip }}</p></div>
<div class="stats"><div class="stat"><div class="num">{{ users|length }}</div><div class="lbl">Usuarios</div></div><div class="stat"><div class="num">{{ conn }}</div><div class="lbl">Conexiones</div></div><div class="stat"><div class="num">{{ svcs.values()|select|list|length }}</div><div class="lbl">Servicios OK</div></div></div>
<div class="section"><h2>➕ Crear Usuario</h2><form action="/create" method="POST"><div class="form-row"><input name="user" placeholder="Usuario" required><input name="pass" placeholder="Contraseña" required><input name="days" type="number" value="30" min="1"></div><button type="submit" class="btn btn-primary" style="margin-top:10px">Crear</button></form></div>
<div class="section"><h2>👥 Usuarios</h2><table><tr><th>Usuario</th><th>Acción</th></tr>{% for u in users %}<tr><td>{{ u.name }}</td><td><a href="/delete/{{ u.name }}" class="btn btn-danger" onclick="return confirm('¿Eliminar?')">Eliminar</a></td></tr>{% endfor %}</table></div>
<div class="section"><h2>⚙️ Servicios</h2><div class="services">{% for n,ok in svcs.items() %}<div class="svc"><span>{{ n }}</span><span class="{{ 'on' if ok else 'off' }}">{{ '✓' if ok else '✗' }}</span></div>{% endfor %}</div></div>
<div class="ports"><strong style="color:#ffd700">📡 Puertos:</strong><div class="ports-grid"><div class="port"><b>SSH:</b> 22, 80, 443, 8080</div><div class="port"><b>Dropbear:</b> 109, 110, 143</div><div class="port"><b>SSL:</b> 444, 445</div><div class="port"><b>WebSocket:</b> 8880</div></div></div></div></body></html>
HTMLEOF

# Servicio panel
cat > /etc/systemd/system/sat-panel.service << 'EOF'
[Unit]
Description=SAT Link Panel
After=network.target
[Service]
WorkingDirectory=/var/www/sat-panel
ExecStart=/usr/bin/python3 /var/www/sat-panel/app.py
Restart=always
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload; systemctl enable sat-panel; systemctl start sat-panel
echo -e "${GREEN}[✓] Panel Web: 8888${NC}"

# ================================
# RESUMEN
# ================================
clear
echo -e "${CYAN}"
echo "╔══════════════════════════════════════════════════════════════╗"
echo "║       SAT LINK - RPi INSTALACIÓN COMPLETA                   ║"
echo "╚══════════════════════════════════════════════════════════════╝"
echo -e "${NC}"
echo -e "${GREEN}IP Local: $IP${NC}\n"
echo -e "${YELLOW}═══════════════════════════════════════════════════${NC}"
echo -e "${CYAN}PUERTOS:${NC}"
echo "  SSH..........: 22, 80, 443, 8080"
echo "  Dropbear.....: 109, 110, 143"
echo "  SSL/Stunnel..: 444, 445"
echo "  WebSocket....: 8880"
echo "  BadVPN.......: 7300"
echo "  Panel Web....: 8888"
echo -e "\n${YELLOW}═══════════════════════════════════════════════════${NC}"
echo -e "${CYAN}PANEL:${NC}"
echo -e "  http://$IP:8888   user: ${GREEN}$PANEL_USER${NC}  pass: ${GREEN}$PANEL_PASS${NC}"
echo -e "  Menú local: ${GREEN}sat-menu${NC}"
echo -e "\n${YELLOW}═══════════════════════════════════════════════════${NC}"
echo -e "${RED}⚠ IMPORTANTE:${NC}"
echo "  Abre puertos en el módem Telmex hacia $IP:"
echo "  TCP: 22, 80, 109, 110, 143, 443, 444, 445, 8080, 8880, 8888"
echo ""
echo -e "${YELLOW}⚠ Si Telmex usa CGNAT (IP compartida), no funcionará.${NC}"
echo -e "${YELLOW}  Solución: pide IP pública o usa el VPS 74.208.153.58 como relay.${NC}"
echo -e "${GREEN}✓ SAT Link RPi listo${NC}"
