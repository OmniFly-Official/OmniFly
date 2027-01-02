# encoding: UTF-8
# OmniFly Rev36.2 - işlem kilidi, güvenli zamanlayıcı ve çökme izi.
# Bu dosya ana dosyanın SONUNDA yüklenir: aşağıdaki sarmalayıcılar etkin
# (en son tanımlanan) metotların üzerine eklenir.

module DroneFlightRig
  # İki seviyeli kilit:
  #   ui         : pencere açan / ana iş parçacığında çalışan işlem (aynı anda tek)
  #   background : harici worker (birleştirme / dönüştürme). Yalnız "ağır"
  #                işlemleri engeller; uçuş, sahne kaydı ve önizleme serbest.
  module Guard
    @owner = nil
    @label = nil
    @background = nil

    def self.locked?
      !@owner.nil?
    end

    def self.background?
      !@background.nil?
    end

    def self.capturing?
      defined?(DroneFlightRig::PhotoSphere) && DroneFlightRig::PhotoSphere.capturing?
    end

    def self.refuse(label)
      busy = @label || @background || 'başka bir işlem'
      text = "OmniFly: '#{label}' başlatılmadı, önce '#{busy}' bitmeli."
      Sketchup.status_text = text
      puts "[OmniFly][Kilit] #{text}"
      false
    end

    def self.acquire(key, label, heavy = false)
      return refuse(label) if @owner || (heavy && @background)

      @owner = key
      @label = label
      true
    end

    def self.release(key)
      return unless @owner == key

      @owner = nil
      @label = nil
    end

    def self.run(key, label, heavy = false)
      return nil unless acquire(key, label, heavy)

      begin
        yield
      ensure
        release(key)
      end
    end

    def self.to_background(key, label)
      @background = label
      release(key)
    end

    def self.end_background
      @background = nil
    end

    # Arka plan zamanlayıcılarından gelen mesajlar: başka pencere açıksa
    # ikinci bir pencere üst üste açılmaz, yalnız konsola yazılır.
    def self.message(text)
      shown = run(:message, 'Bilgi penceresi') do
        UI.messagebox(text)
        true
      end
      puts "[OmniFly] #{text}" unless shown
    end

    # SketchUp hatası: tekrarsız zamanlayıcının içinde pencere açılırsa
    # zamanlayıcı pencere kapanana kadar yeniden ateşlenir. Önce durdurulur.
    def self.defer(seconds)
      done = false
      id = nil
      id = UI.start_timer(seconds, false) do
        next if done

        done = true
        UI.stop_timer(id) if id
        yield
      end
      id
    end

    # Toplu Scene ekleme sırasında sayfa geçiş animasyonu kapatılır.
    def self.quiet_pages
      model = Sketchup.active_model
      options = model && model.options['PageOptions']
      return yield unless options

      old = options['ShowTransition']
      options['ShowTransition'] = false
      begin
        yield
      ensure
        options['ShowTransition'] = old
      end
    end
  end

  # Ağır işlem sırasında SketchUp kapanırsa dosya geride kalır; bir sonraki
  # açılışta okunup performans profili otomatik düşürülür.
  module CrashWatch
    FILE = 'heavy_op.json'.freeze
    @current = nil

    def self.path
      File.join(Performance.data_dir, FILE)
    end

    def self.begin(op, level)
      @current = { 'op' => op, 'level' => level, 'step' => 'başlangıç',
                   'pid' => Process.pid, 'time' => Time.now.to_s }
      Performance.save_json(FILE, @current)
    end

    def self.step(name)
      return unless @current

      @current['step'] = name
      Performance.save_json(FILE, @current)
    end

    def self.finish
      @current = nil
      File.delete(path) if File.file?(path)
    rescue StandardError => e
      Performance.log_once('crashwatch', e)
    end

    def self.alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::EPERM
      true
    rescue StandardError
      false
    end

    # Eklenti yüklenirken bir kez çağrılır.
    def self.recover!
      return false unless File.file?(path)

      data = Performance.load_json(FILE)
      pid = data['pid'].to_i
      # Aynı oturum ya da hâlâ açık ikinci bir SketchUp: çökme değildir.
      return false if pid == Process.pid || (pid > 0 && alive?(pid))

      File.delete(path)
      return false if data['op'].to_s.empty?

      Performance.record_crash(data)
      puts "[OmniFly][Güvenli mod] Önceki oturum '#{data['op']}' işleminde " \
           "(adım: #{data['step']}) kapandı. Profil sınırı: #{Performance.cap}."
      true
    rescue StandardError => e
      Performance.log_once('crashwatch', e)
      false
    end
  end

  # ------------------------------------------------------------------
  # Sarmalayıcılar
  # ------------------------------------------------------------------
  module GuardedCommands
    def capture_4k_snapshot(interactive = true)
      Guard.run(:snapshot, 'Fotoğraf', true) { super }
    end

    def add_waypoint_scene
      return Guard.refuse('Sahne Kaydet') if Guard.capturing?

      Guard.run(:scene, 'Sahne Kaydet') do
        model = Sketchup.active_model
        next unless model

        model.start_operation('OmniFly Sahne Kaydet', true)
        begin
          super
          model.commit_operation
        rescue StandardError => e
          model.abort_operation
          Performance.log_once('Sahne Kaydet', e)
          Sketchup.status_text = "Sahne kaydedilemedi: #{e.message}"
        end
      end
    end

    def clear_all_scenes_and_routes
      Guard.run(:clear, 'Rotaları Temizle', true) do
        model = Sketchup.active_model
        if model && model.respond_to?(:active_path)
          # Düzenleme bağlamı içindeki bir grubu silmek çökertebilir.
          10.times { break unless model.active_path && model.close_active }
        end
        super
      end
    end

    def toggle_flight
      return Guard.refuse('Drone Uçuşu') if Guard.locked?

      SmoothRoutePreview.stop
      super
    end

    def toggle_route_recording
      return Guard.refuse('Rota Kaydı') if Guard.locked?

      super
    end

    def reset_to_origin
      return Guard.refuse('Orijine Dön') if Guard.locked?

      SmoothRoutePreview.stop
      super
    end

    def open_auto_cinematic
      return Guard.refuse('Auto Cinematic') if Guard.locked? || Guard.background?

      super
    end

    def open_settings
      Guard.run(:dialog, 'Ayarlar') { super }
    end

    def open_walk_settings
      Guard.run(:dialog, 'Yürüyüş Ayarları') { super }
    end

    def open_focus_settings
      Guard.run(:dialog, 'Odak Ayarları') { super }
    end
  end

  module GuardedCinematic
    def rev20_process_selection(*args)
      Guard.run(:cinematic, 'Auto Cinematic', true) do
        CrashWatch.begin('Auto Cinematic', Performance.active_level)
        begin
          Guard.quiet_pages { super }
        ensure
          CrashWatch.finish
        end
      end
    end
  end

  module GuardedFlight
    def rev13_finish_route_recording(view = nil)
      Guard.run(:route, 'Rota işleme') { Guard.quiet_pages { super } }
    end

    private

    # Pencere açıkken, çekim veya önizleme sırasında uçuş döngüsü bekler.
    def tick
      return unless @running

      if Guard.locked? || SmoothRoutePreview.playing?
        @resync = true
        @last_time = nil
        return
      end

      if @resync
        # Bekleme sırasında basılan tuşlar sonradan topluca çalışmasın.
        @resync = false
        @accumulator = 0.0
        @last_a_count = @last_b_count = @last_y_count = @last_focus_count = nil
        @last_x_count = @last_walk_count = @last_route_count = nil
      end
      super
    end
  end

  module GuardedSettingsDialog
    def open_dialog(*args)
      Guard.run(:dialog, 'Performans') { super }
    end
  end

  module GuardedOrbitDialog
    def configure(*args)
      Guard.run(:dialog, 'Yörünge Güvenliği') { super }
    end
  end

  module GuardedTransfer
    def import_dialog(*args)
      Guard.run(:dialog, 'Ayar içe aktarma') { super }
    end

    def export_dialog(*args)
      Guard.run(:dialog, 'Ayar dışa aktarma') { super }
    end
  end

  unless const_defined?(:GUARD_INSTALLED)
    GUARD_INSTALLED = true
    singleton_class.prepend(GuardedCommands)
    AutoCinematic.singleton_class.prepend(GuardedCinematic)
    FlightController.prepend(GuardedFlight)
    Performance.singleton_class.prepend(GuardedSettingsDialog)
    Rev34Safety.singleton_class.prepend(GuardedOrbitDialog)
    SettingsTransfer.singleton_class.prepend(GuardedTransfer)
    CrashWatch.recover!
  end
end
