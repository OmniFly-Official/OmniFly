require 'tmpdir'
require 'socket'
require_relative 'load'
$pass=0; $fail=[]
def check(name, cond); if cond; $pass+=1; puts "  OK   #{name}"; else $fail<<name; puts "  FAIL #{name}"; end; end
G=R::Guard; PS=R::PhotoSphere; PF=R::Performance; SP=R::SmoothRoutePreview
def model; Sketchup.active_model; end
def fresh
  UI.reset
  PS.abort_capture
  G.instance_variable_set(:@owner,nil); G.instance_variable_set(:@label,nil); G.end_background
  PS.instance_variable_set(:@worker,nil); PS.instance_variable_set(:@convert,nil)
  SP.stop
  c=R.instance_variable_get(:@flight_controller); c&.stop; R::Receiver.reset
  Sketchup.active_model = Sketchup::Model.new
  $trace.clear
end
def place; PS.store_camera(Geom::Point3d.new(10,10,65)); end
def cmd(name); UI.toolbars[0].items.find{|c| c.text==name}; end
def wait_worker(t=240)
  start=Time.now
  while PS.instance_variable_get(:@worker) && Time.now-start<t
    UI.pump; sleep 0.2
  end
end
def run_capture; 40.times { UI.pump; break unless PS.capturing? }; end

puts '1) 360 uçtan uca (gerçek Python worker)'
fresh; place; PS.capture
job=PS.instance_variable_get(:@job)
check 'çekim başladı, kilit alındı', PS.capturing? && G.locked?
tmp=job[:temp_dir]; out=job[:output]
14.times { UI.pump }
check 'her tikte bir kare: 14 kare', model.active_view.writes.size==14
check 'kareler bitmeden sahne geri yüklenmedi', model.ops.none?{|o| o.include?('geri')}
UI.pump; check 'kamera ayrı adımda', model.ops.none?{|o| o.include?('geri')}
UI.pump; check 'sahne ayrı adımda geri yüklendi', model.shadow_info['Light']==50 && model.shadow_info['Dark']==20 && !model.shadow_info['UseSunForAllShading']
check 'transparent bayrağı yok', $trace.select{|e|e[0]==:op}.all?{|e| e[2].size<=1}
UI.pump
check 'worker başladı, ui kilidi bırakıldı', !PS.instance_variable_get(:@worker).nil? && !G.locked? && G.background?
n=model.active_view.writes.size
R.capture_4k_snapshot(true); R.clear_all_scenes_and_routes; PS.capture; PS.open_viewer
check 'birleştirme sürerken ağır işlemler reddedildi', model.active_view.writes.size==n && !PS.capturing?
R.add_waypoint_scene
check 'birleştirme sürerken sahne kaydı serbest', model.pages.count==1
wait_worker
check 'panorama PNG oluştu', File.file?(out) && File.binread(out,8).include?('PNG')
check 'geçici klasör silindi, kilitler boş', !File.exist?(tmp) && !G.locked? && !G.background?
check 'çökme izi temizlendi', !File.file?(R::CrashWatch.path)
FileUtils.cp(out, '/tmp/pano_e2e.png') if File.file?(out)

puts '2) Çekim sırasında birden fazla tetikleme'
fresh; place; PS.capture; UI.pump
before=model.active_view.writes.size; pages=model.pages.count
PS.capture; R.capture_4k_snapshot(true); R.clear_all_scenes_and_routes; R.add_waypoint_scene
R.toggle_flight; R.open_settings; R.open_auto_cinematic; PS.place_camera; cmd('Pürüzsüz Rota Önizleme').click
check 'hiçbiri araya girmedi', model.active_view.writes.size==before && model.pages.count==pages && !R.instance_variable_get(:@flight_controller)&.running && !SP.playing?
check 'hiç ek pencere açılmadı', UI.messages.size==1
run_capture; check 'çekim yine de tamamlandı', model.active_view.writes.size==14
wait_worker

puts '3) Kare 7 hatası (ekran kartı yazamadı)'
fresh; place; model.active_view.fail_at=7; PS.capture; tmp=PS.instance_variable_get(:@job)[:temp_dir]; run_capture
check 'kilit bırakıldı', !G.locked? && !G.background? && !PS.capturing?
check 'ışık ve işaretçi geri geldi', model.shadow_info['Light']==50 && model.entities.grep(Sketchup::Group).none?(&:hidden?)
check 'geçici klasör ve zamanlayıcı yok', !File.exist?(tmp) && UI.timers.empty?
check 'tek hata penceresi', UI.messages.count{|x|x.include?('tamamlanamadı')}==1

puts '4) Model değişirse'
fresh; place; PS.capture; UI.pump; Sketchup.active_model=Sketchup::Model.new; run_capture
check 'çekim iptal, kilit boş', !PS.capturing? && !G.locked?

puts '5) Kalite penceresi iptal'
fresh; place; UI.answer_input=:cancel; PS.capture
check 'kilit kalmadı', !G.locked? && !PS.capturing?

puts '6) Pencere açıkken gamepad'
fresh
sock=UDPSocket.new; seq=0
send=->(y){seq+=1; d={seq:seq,bridge_alive:true,connected:true,axes:{x:0,y:0,z:0,r:0,u:0,v:0},button_pressed:{},dpad_pressed:{},a_count:0,b_count:0,x_count:0,y_count:y,focus_count:0,walk_count:0,route_count:0}
  R::ControllerProfile.define_singleton_method(:apply){|raw| raw}
  sock.send(JSON.generate(d),0,'127.0.0.1',9988); sleep 0.02}
R.toggle_flight
c=R.instance_variable_get(:@flight_controller)
send.(0); UI.pump; send.(1); UI.pump
check 'normalde Y tuşu fotoğraf alır', model.active_view.writes.size==1
UI.on_modal=->{ send.(2) }
R.open_settings
check 'ayar penceresi açıkken Y yok sayıldı', model.active_view.writes.size==1
UI.on_modal=nil; send.(2); UI.pump; UI.pump
check 'kapanınca birikmiş basış çalışmadı', model.active_view.writes.size==1
send.(3); UI.pump
check 'sonraki basış normal çalışıyor', model.active_view.writes.size==2
c.stop

puts '7) Önizleme: tekrar tıklayınca dur'
fresh; R.toggle_flight; R.instance_variable_get(:@flight_controller).stop
samples=(0..9).map{|i|{point:Geom::Point3d.new(i*40,0,60),yaw:0.0,pitch:0.0}}
SP.set(samples); b=cmd('Pürüzsüz Rota Önizleme')
base_timers=UI.timers.size; b.click; puts "     (önceden #{base_timers} zamanlayıcı: Bridge deneme sayacı)"; check 'başladı', SP.playing? && b.proc_v.call==MF_CHECKED
b.click; check 'ikinci tıkta durdu', !SP.playing? && UI.timers.size==base_timers && b.proc_v.call==MF_UNCHECKED
check 'uyarı penceresi açılmadı', UI.messages.empty?
b.click; check 'üçüncü tıkta yeniden başladı', SP.playing?
SP.stop
SP.set_segments([samples,samples]); b.click; check 'kesmeli rota başladı', SP.playing?
b.click; check 'kesmeli rota durdu', !SP.playing?

puts '8) Tekrarsız zamanlayıcıda modal pencere (SketchUp hatası)'
UI.reset; n=0; UI.start_timer(0.05,false){ n+=1; UI.messagebox('x') }; UI.pump
check "taklit hatayı üretiyor (eski yöntem #{n} kez çalıştı)", n>1
UI.reset; n=0; G.defer(0.05){ n+=1; UI.messagebox('x') }; UI.pump
check 'Guard.defer tek kez çalıştırdı', n==1

puts '9) Auto Cinematic sarmalayıcısı ve sayfa geçişi'
check 'sarmalayıcı etkin', R::AutoCinematic.singleton_class.ancestors.index(R::GuardedCinematic) < R::AutoCinematic.singleton_class.ancestors.index(R::AutoCinematic.singleton_class)
fresh; G.acquire(:x,'deneme'); R::AutoCinematic.rev20_process_selection('a','b','c','d')
check 'meşgulken çalışmadı', UI.messages.empty?; G.release(:x)

puts '10) Manuel rota -> Scene (iç içe işlem yok)'
fresh; R.toggle_flight; c=R.instance_variable_get(:@flight_controller); c.stop
c.send(:rev13_route_init); c.instance_variable_set(:@route_recording,true)
c.instance_variable_set(:@route_samples,(0..30).map{|i|{point:Geom::Point3d.new(i*12,i*3,60),yaw:i.to_f,pitch:0.0}})
c.instance_variable_set(:@pos,Geom::Point3d.new(372,93,60))
c.finish_route_recording_from_ui(model.active_view)
check "Scene oluştu (#{model.pages.count})", model.pages.count>=14
check 'geçiş ayarı geri geldi, kilit boş', model.options['PageOptions']['ShowTransition']==true && !G.locked? && model.open_op.nil?
R.clear_all_scenes_and_routes
check 'temizleme çalıştı', model.pages.count==0 && model.open_op.nil?

puts '11) Donanım profili'
def hw(h); PF.instance_variable_set(:@hardware,h); PF.instance_variable_set(:@hardware_level,nil); PF.hardware_level; end
PF.reset_safe_mode; PF.instance_variable_set(:@mode,'auto')
check 'GeForce 840M 2 GB -> Düşük', PF.weak_gpu?('NVIDIA GeForce 840M',2.0) && hw(threads:4,ram_gb:8.0,gpu:'NVIDIA GeForce 840M',vram_gb:2.0,integrated:false,weak_gpu:true)=='low'
check 'MX150 / HD 5500 zayıf sayılıyor', PF.weak_gpu?('NVIDIA GeForce MX150',nil) && PF.weak_gpu?('Intel(R) HD Graphics 5500',1.0)
check 'RTX 3060 / GTX 970M / RTX 4070 Laptop zayıf değil', !PF.weak_gpu?('NVIDIA GeForce RTX 3060',12.0) && !PF.weak_gpu?('NVIDIA GeForce GTX 970M',3.0) && !PF.weak_gpu?('NVIDIA GeForce RTX 4070 Laptop GPU',8.0)
check 'güçlü PC -> Yüksek', hw(threads:16,ram_gb:32.0,vram_gb:12.0,integrated:false,weak_gpu:false)=='high'
check 'bilinmeyen RAM -> Düşük', hw(threads:8,ram_gb:nil)=='low'

puts '12) Çökme izi ve güvenli mod'
hw(threads:16,ram_gb:32.0,vram_gb:12.0,integrated:false,weak_gpu:false)
pid=spawn('true'); Process.wait(pid)
PF.save_json('heavy_op.json','op'=>'360','level'=>'high','step'=>'sahne geri yükleme','pid'=>pid)
check 'çökme algılandı', R::CrashWatch.recover!
check 'profil Orta ile sınırlandı', PF.recommended=='medium' && PF.active_level=='medium'
check 'ışık değiştirme kapatıldı', PF.skip_lighting?
fresh; place; PS.capture; run_capture
check 'güvenli modda ışığa dokunulmadı', $trace.count{|e|e[0]==:write}==14 && model.shadow_info['Light']==50
wait_worker
PF.instance_variable_set(:@state,nil); check 'sınır diske yazılmış', PF.cap=='medium'
PF.reset_safe_mode; check 'sıfırlanınca Yüksek', PF.recommended=='high' && !PF.skip_lighting?
PF.save_json('heavy_op.json','op'=>'360','level'=>'high','step'=>'x','pid'=>Process.ppid)
check 'açık ikinci SketchUp çökme sayılmaz', !R::CrashWatch.recover!
R::CrashWatch.finish
File.write(R::CrashWatch.path,'{bozuk')
check 'bozuk iz dosyası sorun çıkarmaz', !R::CrashWatch.recover!

puts '13) Görüntü dönüştürme (arayüz bloklanmadan)'
fresh; src=File.join(Dir.tmpdir,'t.bmp'); system('python3','-c',"from PIL import Image; Image.new('RGB',(64,32),'red').save('#{src}')")
UI.open_path=src; PS.open_viewer
check 'hemen geri döndü, arka planda', G.background? && !G.locked?
t=Time.now; (UI.pump; sleep 0.1) while PS.instance_variable_get(:@convert) && Time.now-t<30
check 'görüntüleyici açıldı', UI::HtmlDialog.all.last&.visible? && !G.background?
File.write(src,'bozuk'); PS.open_viewer
t=Time.now; (UI.pump; sleep 0.1) while PS.instance_variable_get(:@convert) && Time.now-t<30
check 'bozuk dosya: tek mesaj, kilit boş', UI.messages.count{|x|x.include?('dönüştürülemedi')}==1 && !G.background?

puts '14) Rastgele stres (600 adım)'
fresh; place; rng=Random.new(7); errs=[]
acts=[->{PS.capture},->{R.capture_4k_snapshot(true)},->{R.clear_all_scenes_and_routes},->{R.add_waypoint_scene},->{R.toggle_flight},
      ->{SP.set(samples) if R.instance_variable_get(:@flight_controller); SP.toggle},->{R.open_settings},->{R.reset_to_origin},->{place unless G.locked?}]
UI.on_modal=->{ a=acts[rng.rand(acts.size)]; a.call }
600.times do
  begin
    rng.rand<0.5 ? UI.pump : acts[rng.rand(acts.size)].call
  rescue => e
    errs << "#{e.class}: #{e.message} #{e.backtrace[0]}"
  end
end
UI.on_modal=nil; run_capture; wait_worker; SP.stop; R.instance_variable_get(:@flight_controller)&.stop
check "yakalanmayan hata yok #{errs.uniq.first(3)}", errs.empty?
check 'sonunda kilit / açık işlem yok', !G.locked? && !G.background? && model.open_op.nil? && !PS.capturing?

puts "\nSONUÇ: #{$pass} geçti, #{$fail.size} kaldı #{$fail}"
exit($fail.empty? ? 0 : 1)
