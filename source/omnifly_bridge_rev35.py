import os
os.environ.setdefault("PYGAME_HIDE_SUPPORT_PROMPT", "1")

import time, socket, json, ctypes, tempfile, traceback
from ctypes import wintypes

ERROR_ALREADY_EXISTS = 183
_kernel32 = ctypes.WinDLL("kernel32.dll", use_last_error=True)
_mutex = _kernel32.CreateMutexW(None, False, "Local\\DroneFPV_Bridge_Rev33")
if not _mutex or ctypes.get_last_error() == ERROR_ALREADY_EXISTS:
    raise SystemExit(0)

try:
    import pygame
    pygame.init()
    pygame.joystick.init()
    PYGAME_AVAILABLE = True
except Exception:
    pygame = None
    PYGAME_AVAILABLE = False

UDP_IP="127.0.0.1"; UDP_PORT=9988
SEND_HZ=60.0; SEND_INTERVAL=1.0/SEND_HZ
SCAN_INTERVAL=0.20; SDL_REINIT_INTERVAL=0.50; HEARTBEAT_INTERVAL=0.20
DISCONNECT_FAILURE_LIMIT=8; DEADZONE_RAW=4500
JOYERR_NOERROR=0; JOY_RETURNALL=0x000000FF; MAX_JOYSTICKS=16
LOG_PATH=os.path.join(tempfile.gettempdir(),"DroneFPV_Bridge_Rev33.log")

def log(msg):
    line=f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}"
    try: print(line)
    except Exception: pass
    try:
        with open(LOG_PATH,"a",encoding="utf-8") as f: f.write(line+"\n")
    except Exception: pass

class JOYINFOEX(ctypes.Structure):
    _fields_=[("dwSize",wintypes.DWORD),("dwFlags",wintypes.DWORD),
    ("dwXpos",wintypes.DWORD),("dwYpos",wintypes.DWORD),("dwZpos",wintypes.DWORD),
    ("dwRpos",wintypes.DWORD),("dwUpos",wintypes.DWORD),("dwVpos",wintypes.DWORD),
    ("dwButtons",wintypes.DWORD),("dwButtonNumber",wintypes.DWORD),("dwPOV",wintypes.DWORD),
    ("dwReserved1",wintypes.DWORD),("dwReserved2",wintypes.DWORD)]

MAXPNAMELEN=32; MAX_JOYSTICKOEMVXDNAME=260
class JOYCAPSW(ctypes.Structure):
    _fields_=[("wMid",wintypes.WORD),("wPid",wintypes.WORD),
    ("szPname",wintypes.WCHAR*MAXPNAMELEN),
    ("wXmin",wintypes.UINT),("wXmax",wintypes.UINT),("wYmin",wintypes.UINT),("wYmax",wintypes.UINT),
    ("wZmin",wintypes.UINT),("wZmax",wintypes.UINT),("wNumButtons",wintypes.UINT),
    ("wPeriodMin",wintypes.UINT),("wPeriodMax",wintypes.UINT),
    ("wRmin",wintypes.UINT),("wRmax",wintypes.UINT),("wUmin",wintypes.UINT),("wUmax",wintypes.UINT),
    ("wVmin",wintypes.UINT),("wVmax",wintypes.UINT),("wCaps",wintypes.UINT),
    ("wMaxAxes",wintypes.UINT),("wNumAxes",wintypes.UINT),("wMaxButtons",wintypes.UINT),
    ("szRegKey",wintypes.WCHAR*MAXPNAMELEN),("szOEMVxD",wintypes.WCHAR*MAX_JOYSTICKOEMVXDNAME)]

try:
    winmm=ctypes.WinDLL("winmm.dll")
    winmm.joyGetPosEx.argtypes=[wintypes.UINT,ctypes.POINTER(JOYINFOEX)]
    winmm.joyGetPosEx.restype=wintypes.UINT
    winmm.joyGetDevCapsW.argtypes=[wintypes.UINT,ctypes.POINTER(JOYCAPSW),wintypes.UINT]
    winmm.joyGetDevCapsW.restype=wintypes.UINT
    winmm.joyGetNumDevs.argtypes=[]; winmm.joyGetNumDevs.restype=wintypes.UINT
    try:
        winmm.joyConfigChanged.argtypes=[wintypes.DWORD]
        winmm.joyConfigChanged.restype=wintypes.UINT
    except Exception: pass
except Exception as exc:
    log(f"[UYARI] WinMM yuklenemedi: {exc}")
    winmm=None

def new_info():
    i=JOYINFOEX(); i.dwSize=ctypes.sizeof(JOYINFOEX); i.dwFlags=JOY_RETURNALL; return i

def get_caps(jid):
    if winmm is None: return None
    c=JOYCAPSW()
    try:
        if winmm.joyGetDevCapsW(jid,ctypes.byref(c),ctypes.sizeof(c))==JOYERR_NOERROR: return c
    except Exception: pass
    return None

sock=socket.socket(socket.AF_INET,socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET,socket.SO_SNDBUF,8192)

backend=None; current_device=None; sdl_joystick=None
device_name="Gamepad bekleniyor"; device_id="Aygit bagli degil"; device_info=""
cx=cy=cz=cr=cu=cv=32767
sequence=0; failures=0; last_scan=0.0; last_sdl_reinit=0.0; last_heartbeat=0.0; last_config_refresh=0.0
button_counts={i:0 for i in range(1,33)}
last_button_states={i:False for i in range(1,33)}
dpad_counts={k:0 for k in ("dpad_up","dpad_down","dpad_left","dpad_right")}
last_dpad_states={k:False for k in dpad_counts}
a_count=b_count=x_count=y_count=0
focus_count=walk_count=route_count=0
last_a=last_b=last_x=last_y=False
last_focus=last_walk=last_route=False

def refresh_winmm(force=False):
    global last_config_refresh
    if winmm is None: return
    now=time.perf_counter()
    if not force and now-last_config_refresh<1.0: return
    last_config_refresh=now
    try:
        if hasattr(winmm,"joyConfigChanged"): winmm.joyConfigChanged(0)
    except Exception: pass

def calibrate(info):
    global cx,cy,cz,cr,cu,cv
    cx,cy,cz,cr,cu,cv=int(info.dwXpos),int(info.dwYpos),int(info.dwZpos),int(info.dwRpos),int(info.dwUpos),int(info.dwVpos)

def norm(raw,center):
    d=float(raw)-float(center)
    if abs(d)<=DEADZONE_RAW: return 0.0
    if d>0: return min(1.0,(d-DEADZONE_RAW)/max(1.0,65535.0-center-DEADZONE_RAW))
    return max(-1.0,(d+DEADZONE_RAW)/max(1.0,center-DEADZONE_RAW))

def dead(v,dz=.08):
    v=float(v)
    return 0.0 if abs(v)<dz else max(-1.0,min(1.0,v))

def release_device(reason=""):
    global backend,current_device,sdl_joystick,failures
    if reason: log(f"[INFO] Aygit birakildi: {reason}")
    backend=None; current_device=None; sdl_joystick=None; failures=0

def scan_winmm():
    global backend,current_device,device_name,device_id,device_info
    if winmm is None: return False
    refresh_winmm()  # en fazla saniyede bir
    try: count=max(MAX_JOYSTICKS,int(winmm.joyGetNumDevs()))
    except Exception: count=MAX_JOYSTICKS
    for jid in range(min(count,32)):
        info=new_info()
        if winmm.joyGetPosEx(jid,ctypes.byref(info))!=JOYERR_NOERROR: continue
        calibrate(info); caps=get_caps(jid)
        if caps:
            name=caps.szPname or f"Gamepad #{jid}"; mid,pid=int(caps.wMid),int(caps.wPid)
        else:
            name=f"Gamepad #{jid}"; mid=pid=0
        backend="WinMM"; current_device=jid; device_name=name
        device_id=f"Aygit: {mid}-{pid} (0x{mid:04X},0x{pid:04X})"; device_info=f"WinMM Joystick #{jid}"
        log(f"[OK] WinMM: {device_name} / joy#{jid}"); return True
    return False

def scan_sdl():
    global backend,current_device,sdl_joystick,device_name,device_id,device_info,last_sdl_reinit
    if not PYGAME_AVAILABLE: return False
    try: pygame.event.pump()
    except Exception: pass
    now=time.perf_counter()
    try: count=pygame.joystick.get_count()
    except Exception: count=0
    if count<=0 and now-last_sdl_reinit>=SDL_REINIT_INTERVAL:
        last_sdl_reinit=now
        try:
            pygame.joystick.quit(); pygame.joystick.init(); pygame.event.pump()
            count=pygame.joystick.get_count()
        except Exception as exc:
            log(f"[UYARI] SDL reinit: {exc}"); count=0
    if count<=0: return False
    try:
        joy=pygame.joystick.Joystick(0); joy.init()
        backend="SDL2"; current_device=0; sdl_joystick=joy
        device_name=joy.get_name() or "SDL Gamepad"
        try: guid=joy.get_guid()
        except Exception: guid="unknown"
        device_id=f"SDL GUID: {guid}"
        device_info=f"SDL2 / {joy.get_numaxes()} eksen / {joy.get_numbuttons()} tus"
        log(f"[OK] SDL2: {device_name} / GUID={guid}"); return True
    except Exception as exc:
        log(f"[UYARI] SDL acilamadi: {exc}"); return False

def scan_device():
    global last_scan
    now=time.perf_counter()
    if now-last_scan<SCAN_INTERVAL: return False
    last_scan=now
    return scan_winmm() or scan_sdl()

def semantic_packet(axes,buttons,dpad):
    global sequence,a_count,b_count,x_count,y_count,focus_count,walk_count,route_count
    global last_a,last_b,last_x,last_y,last_focus,last_walk,last_route

    for i in range(1,33):
        state=bool(buttons.get(str(i),False))
        if state and not last_button_states[i]: button_counts[i]+=1
        last_button_states[i]=state
    for k,state in dpad.items():
        if state and not last_dpad_states[k]: dpad_counts[k]+=1
        last_dpad_states[k]=state

    up,down,left,right=dpad["dpad_up"],dpad["dpad_down"],dpad["dpad_left"],dpad["dpad_right"]
    if up and not last_walk: walk_count+=1
    if right and not last_route: route_count+=1
    if left and not last_focus: focus_count+=1
    last_walk,last_route,last_focus=up,right,left

    ba,bb,bx,by=[bool(buttons.get(str(i),False)) for i in (1,2,3,4)]
    if ba and not last_a: a_count+=1
    if bb and not last_b: b_count+=1
    if bx and not last_x: x_count+=1
    if by and not last_y: y_count+=1
    last_a,last_b,last_x,last_y=ba,bb,bx,by

    yaw=(1.0 if buttons.get("5") else 0.0)-(1.0 if buttons.get("6") else 0.0)
    alt=-(1.0 if buttons.get("7") else 0.0)+(1.0 if buttons.get("8") else 0.0)
    x,y,z,r,u,v=[axes[k] for k in ("x","y","z","r","u","v")]
    rx=z if abs(z)>=abs(u) else u
    ry=r if abs(r)>=abs(v) else v
    sequence+=1
    return {
      "seq":sequence,"bridge_alive":True,"connected":True,"backend":backend,
      "source":f"{backend} / {device_name}","device_name":device_name,"device_id":device_id,"device_info":device_info,
      "axes":axes,"button_pressed":buttons,"button_counts":{str(k):v for k,v in button_counts.items()},
      "dpad_pressed":dpad,"dpad_counts":dpad_counts.copy(),
      "pov":0 if up else 18000 if down else 27000 if left else 9000 if right else 65535,
      "lx":x,"ly":-y,"rx":rx,"ry":-ry,"alt":max(-1,min(1,alt)),"yaw":max(-1,min(1,yaw)),
      "btn_a":ba,"btn_b":bb,"btn_x":bx,"btn_y":by,
      "a_count":a_count,"b_count":b_count,"x_count":x_count,"y_count":y_count,
      "focus_count":focus_count,"walk_count":walk_count,"route_count":route_count,
      "dpad_up":up,"dpad_down":down,"dpad_left":left,"dpad_right":right,
      "r2_pressed":bool(buttons.get("8",False)),"l2_pressed":bool(buttons.get("7",False)),
      "raw_buttons":sum((1<<(i-1)) for i in range(1,33) if buttons.get(str(i),False))
    }

def read_winmm():
    global failures
    info=new_info(); result=winmm.joyGetPosEx(current_device,ctypes.byref(info))
    if result!=JOYERR_NOERROR:
        failures+=1
        if failures>=DISCONNECT_FAILURE_LIMIT:
            refresh_winmm(force=True); release_device(f"WinMM read={result}")
        return None
    failures=0
    axes={"x":norm(info.dwXpos,cx),"y":norm(info.dwYpos,cy),"z":norm(info.dwZpos,cz),
          "r":norm(info.dwRpos,cr),"u":norm(info.dwUpos,cu),"v":norm(info.dwVpos,cv)}
    bits=int(info.dwButtons)
    buttons={str(i):bool(bits&(1<<(i-1))) for i in range(1,33)}
    pov=int(info.dwPOV)
    dpad={"dpad_up":pov==0,"dpad_down":pov==18000,"dpad_left":pov==27000,"dpad_right":pov==9000}
    return semantic_packet(axes,buttons,dpad)

def read_sdl():
    global failures
    try:
        pygame.event.pump(); joy=sdl_joystick
        if joy is None or not joy.get_init(): raise RuntimeError("SDL joystick inactive")
        vals=[dead(joy.get_axis(i)) for i in range(min(joy.get_numaxes(),6))]
        vals += [0.0]*(6-len(vals))
        axes=dict(zip(("x","y","z","r","u","v"),vals))
        n=joy.get_numbuttons()
        buttons={str(i):(i<=n and bool(joy.get_button(i-1))) for i in range(1,33)}
        hx=hy=0
        if joy.get_numhats()>0: hx,hy=joy.get_hat(0)
        dpad={"dpad_up":hy>0,"dpad_down":hy<0,"dpad_left":hx<0,"dpad_right":hx>0}
        failures=0
        return semantic_packet(axes,buttons,dpad)
    except Exception as exc:
        failures+=1
        if failures>=3: release_device(f"SDL read: {exc}")
        return None

def read_controller():
    if backend is None:
        scan_device(); return None
    if backend=="WinMM": return read_winmm()
    if backend=="SDL2": return read_sdl()
    release_device("unknown backend"); return None

def heartbeat():
    global sequence
    sequence+=1
    return {
      "seq":sequence,"bridge_alive":True,"connected":False,"backend":"WinMM + SDL2",
      "source":"Bridge / Gamepad bekleniyor","device_name":"Gamepad bekleniyor","device_id":"Aygit bagli degil",
      "device_info":"250 ms hot-plug; WinMM + SDL2 fallback",
      "axes":{k:0.0 for k in ("x","y","z","r","u","v")},
      "button_pressed":{str(i):False for i in range(1,33)},
      "button_counts":{str(k):v for k,v in button_counts.items()},
      "dpad_pressed":{k:False for k in dpad_counts},"dpad_counts":dpad_counts.copy(),
      "pov":65535,"lx":0.0,"ly":0.0,"rx":0.0,"ry":0.0,"alt":0.0,"yaw":0.0,
      "btn_a":False,"btn_b":False,"btn_x":False,"btn_y":False,
      "a_count":a_count,"b_count":b_count,"x_count":x_count,"y_count":y_count,
      "focus_count":focus_count,"walk_count":walk_count,"route_count":route_count,
      "dpad_up":False,"dpad_down":False,"dpad_left":False,"dpad_right":False,
      "r2_pressed":False,"l2_pressed":False,"raw_buttons":0
    }

def send(data):
    sock.sendto(json.dumps(data,separators=(",",":")).encode("utf-8"),(UDP_IP,UDP_PORT))

def main():
    global last_heartbeat
    log("="*64)
    log("DRONE BRIDGE REV33 - WinMM + SDL2/Pygame")
    log(f"pygame={'OK' if PYGAME_AVAILABLE else 'YOK'} | {LOG_PATH}")
    next_send=time.perf_counter(); last_wait=0.0
    refresh_winmm(force=True)
    while True:
        try: data=read_controller()
        except Exception as exc:
            log(f"[HATA] {exc}"); log(traceback.format_exc()); release_device("exception"); data=None
        now=time.perf_counter()
        if data is not None:
            try: send(data)
            except OSError as exc: log(f"[UYARI] UDP: {exc}")
        elif now-last_heartbeat>=HEARTBEAT_INTERVAL:
            try: send(heartbeat()); last_heartbeat=now
            except OSError as exc: log(f"[UYARI] heartbeat: {exc}")
        if backend is None and now-last_wait>3:
            log("[INFO] Gamepad araniyor: WinMM -> SDL2"); last_wait=now
        next_send+=SEND_INTERVAL
        remain=next_send-time.perf_counter()
        if remain>0: time.sleep(remain)
        elif remain<-.25: next_send=time.perf_counter()

if __name__=="__main__":
    try: main()
    except KeyboardInterrupt: log("[INFO] Bridge kapatildi.")
