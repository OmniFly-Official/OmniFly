require 'sketchup.rb'
require 'fileutils'
require 'socket'
require 'json'
require 'tmpdir'
require File.join(File.dirname(__FILE__), 'omnifly_performance')

module DroneFlightRig
  UDP_IP   = '127.0.0.1'.freeze
  UDP_PORT = 9988

  SETTINGS_SECTION = 'DroneFlightRig'.freeze
  SETTINGS_FORMAT  = 'DroneFlightRigSettings'.freeze
  SETTINGS_VERSION = 8

  TIMER_INTERVAL = 1.0 / 60.0
  FIXED_STEP     = 1.0 / 120.0
  MAX_FRAME_DT   = 0.10
  MAX_SUBSTEPS   = 12

  CAMERA_INTERVAL = 1.0 / 60.0
  SIGNAL_TIMEOUT  = 0.50
  STATUS_INTERVAL = 0.25
  REFERENCE_FPS   = 60.0

  START_X = 0.0
  START_Y = 0.0
  START_Z = 150.0

  DEFAULT_SPEED         = 7.0
  DEFAULT_VERTICAL      = 7.0
  DEFAULT_YAW           = 2.5
  DEFAULT_PITCH         = 2.0
  DEFAULT_DRAG          = 0.94
  DEFAULT_DEADZONE      = 0.14
  DEFAULT_LOOK_DISTANCE = 400.0

  # Odak noktası, seçilen Group / Component'ın kendi yerel
  # bounding box'ı içinde yüzde ile tanımlanır.
  DEFAULT_FOCUS_X_PCT = 50.0
  DEFAULT_FOCUS_Y_PCT = 50.0
  DEFAULT_FOCUS_Z_PCT = 50.0

  # Ek ofsetler SketchUp'ın dahili uzunluk biriminde saklanır.
  DEFAULT_FOCUS_OFFSET_X = 0.0
  DEFAULT_FOCUS_OFFSET_Y = 0.0
  DEFAULT_FOCUS_OFFSET_Z = 0.0

  VELOCITY_EPSILON = 0.0015
  CAMERA_EPSILON   = 0.00005

  # ==========================================================
  # UDP RECEIVER
  # ==========================================================
  module Receiver
    @socket = nil
    @last_state = nil
    @last_packet_at = nil

    def self.start
      return true if @socket && !@socket.closed?

      begin
        @socket = UDPSocket.new
        @socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true) rescue nil
        @socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 65_536) rescue nil
        @socket.bind(UDP_IP, UDP_PORT)

        @last_state = nil
        @last_packet_at = nil

        puts "[Drone] UDP dinleniyor: #{UDP_IP}:#{UDP_PORT}"
        true
      rescue StandardError => e
        puts "[Drone] UDP baslatma hatasi: #{e.class}: #{e.message}"
        reset
        false
      end
    end

    def self.get_data
      return nil unless start

      latest_packet = nil

      loop do
        begin
          latest_packet = @socket.recv_nonblock(8192)
        rescue IO::WaitReadable, Errno::EAGAIN
          break
        rescue StandardError => e
          puts "[Drone] UDP okuma hatasi: #{e.class}: #{e.message}"
          break
        end
      end

      if latest_packet
        begin
          parsed = JSON.parse(latest_packet)

          if parsed.is_a?(Hash)
            @last_state = parsed
            @last_packet_at =
              Process.clock_gettime(Process::CLOCK_MONOTONIC)
          end
        rescue JSON::ParserError
        end
      end

      return nil unless @last_state && @last_packet_at

      age =
        Process.clock_gettime(Process::CLOCK_MONOTONIC) -
        @last_packet_at

      return nil if age > SIGNAL_TIMEOUT

      @last_state
    end

    def self.reset
      begin
        @socket.close if @socket && !@socket.closed?
      rescue StandardError
      end

      @socket = nil
      @last_state = nil
      @last_packet_at = nil
      true
    end
  end

  # ==========================================================
  # KALICI AYARLAR
  # ==========================================================
  module Settings
    KEYS = [
      :speed,
      :vertical,
      :yaw,
      :pitch,
      :drag,
      :deadzone,
      :look_distance,
      :focus_x_pct,
      :focus_y_pct,
      :focus_z_pct,
      :focus_offset_x,
      :focus_offset_y,
      :focus_offset_z
    ].freeze

    DEFAULTS = {
      speed: DEFAULT_SPEED,
      vertical: DEFAULT_VERTICAL,
      yaw: DEFAULT_YAW,
      pitch: DEFAULT_PITCH,
      drag: DEFAULT_DRAG,
      deadzone: DEFAULT_DEADZONE,
      look_distance: DEFAULT_LOOK_DISTANCE,
      focus_x_pct: DEFAULT_FOCUS_X_PCT,
      focus_y_pct: DEFAULT_FOCUS_Y_PCT,
      focus_z_pct: DEFAULT_FOCUS_Z_PCT,
      focus_offset_x: DEFAULT_FOCUS_OFFSET_X,
      focus_offset_y: DEFAULT_FOCUS_OFFSET_Y,
      focus_offset_z: DEFAULT_FOCUS_OFFSET_Z
    }.freeze

    def self.read(key, default = nil)
      fallback = default.nil? ? DEFAULTS[key.to_sym] : default

      value = Sketchup.read_default(SETTINGS_SECTION, key.to_s, fallback)
      number = Float(value)
      number.finite? ? number : fallback.to_f
    rescue StandardError, SyntaxError
      fallback.to_f
    end

    def self.write(key, value)
      Sketchup.write_default(
        SETTINGS_SECTION,
        key.to_s,
        value.to_f
      )
    end

    def self.all
      values = {}

      KEYS.each do |key|
        values[key] = read(key)
      end

      validate(values)
    end

    def self.validate(values)
      output = {}

      KEYS.each do |key|
        raw =
          values[key] ||
          values[key.to_s] ||
          DEFAULTS[key]

        number = raw.respond_to?(:to_f) ? raw.to_f : Float::NAN
        output[key] = number.finite? ? number : DEFAULTS[key].to_f
      end

      # Sıfır/negatif hız hareketi kilitler; varsayılana dön.
      [:speed, :vertical, :yaw, :pitch].each do |key|
        output[key] = DEFAULTS[key] if output[key] <= 0.0
      end
      output[:speed] = [output[:speed], 500.0].min
      output[:vertical] = [output[:vertical], 500.0].min
      output[:yaw] = [output[:yaw], 20.0].min
      output[:pitch] = [output[:pitch], 20.0].min
      output[:look_distance] = [output[:look_distance], 1_000_000.0].min

      output[:speed] =
        [output[:speed], 0.01].max

      output[:vertical] =
        [output[:vertical], 0.01].max

      output[:yaw] =
        [output[:yaw], 0.01].max

      output[:pitch] =
        [output[:pitch], 0.01].max

      output[:drag] =
        [[output[:drag], 0.0].max, 0.9999].min

      output[:deadzone] =
        [[output[:deadzone], 0.0].max, 0.95].min

      output[:look_distance] =
        [output[:look_distance], 1.0].max

      [:focus_x_pct, :focus_y_pct, :focus_z_pct].each do |key|
        output[key] =
          [[output[key], 0.0].max, 100.0].min
      end

      output
    end

    def self.apply(values)
      validated = validate(values)

      validated.each do |key, value|
        write(key, value)
      end

      validated
    end

    def self.migrate!
      version =
        Sketchup.read_default(
          SETTINGS_SECTION,
          'settings_version',
          0
        ).to_i

      return if version >= SETTINGS_VERSION

      current_drag =
        Sketchup.read_default(
          SETTINGS_SECTION,
          'drag',
          nil
        )

      if current_drag.nil? ||
         (current_drag.to_f - 0.85).abs < 0.000001
        write(:drag, DEFAULT_DRAG)
      end

      # Yeni odak ayarları eski kullanıcı ayarlarını bozmadan
      # ilk kez varsayılan değerleriyle oluşur.
      DEFAULTS.each do |key, value|
        existing =
          Sketchup.read_default(
            SETTINGS_SECTION,
            key.to_s,
            nil
          )

        write(key, value) if existing.nil?
      end

      Sketchup.write_default(
        SETTINGS_SECTION,
        'settings_version',
        SETTINGS_VERSION
      )
    end

    def self.test_mode?
      !!(@dialog && @dialog.visible?)
    rescue StandardError
      false
    end

    def self.open_dialog
      current = all

      prompts = [
        'Yatay Uçuş Hızı',
        'Dikey İrtifa Hızı',
        'Yaw / Dönüş Hızı',
        'Kamera Pitch Hızı',
        'Sürtünme / Atalet (0.0 - 0.9999)',
        'Gamepad Deadzone (0.0 - 0.95)',
        'Kamera Görüş Mesafesi'
      ]

      defaults = [
        current[:speed],
        current[:vertical],
        current[:yaw],
        current[:pitch],
        current[:drag],
        current[:deadzone],
        current[:look_distance]
      ]

      result =
        UI.inputbox(
          prompts,
          defaults,
          'OmniFly - Uçuş Ayarları'
        )

      return false unless result

      apply(
        speed: result[0],
        vertical: result[1],
        yaw: result[2],
        pitch: result[3],
        drag: result[4],
        deadzone: result[5],
        look_distance: result[6]
      )

      true
    end

    def self.open_focus_dialog
      current = all

      prompts = [
        'Odak X (%) - Sol 0 / Sağ 100',
        'Odak Y (%) - Ön 0 / Arka 100',
        'Odak Z (%) - Alt 0 / Üst 100',
        'Ek X Ofseti',
        'Ek Y Ofseti',
        'Ek Z Ofseti'
      ]

      defaults = [
        current[:focus_x_pct],
        current[:focus_y_pct],
        current[:focus_z_pct],
        current[:focus_offset_x].to_l,
        current[:focus_offset_y].to_l,
        current[:focus_offset_z].to_l
      ]

      result =
        UI.inputbox(
          prompts,
          defaults,
          'OmniFly - Odak Noktası'
        )

      return false unless result

      apply(
        focus_x_pct: result[0],
        focus_y_pct: result[1],
        focus_z_pct: result[2],
        focus_offset_x: result[3],
        focus_offset_y: result[4],
        focus_offset_z: result[5]
      )

      FocusLock.refresh
      true
    end
  end

  # ==========================================================
  # AYAR İÇE / DIŞA AKTARMA
  # Odak noktası ayarları da aynı JSON dosyasına dahildir.
  # ==========================================================
  module SettingsTransfer
    def self.document
      settings = {}

      Settings.all.each do |key, value|
        settings[key.to_s] = value.to_f
      end

      {
        'format' => SETTINGS_FORMAT,
        'version' => SETTINGS_VERSION,
        'settings' => settings
      }
    end

    def self.export_dialog
      home =
        ENV['USERPROFILE'] ||
        ENV['HOME'] ||
        Dir.home

      documents =
        File.join(home, 'Documents')

      documents = home unless File.directory?(documents)

      default_name =
        "Drone_Ayarlari_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json"

      path =
        UI.savepanel(
          'Drone Ayarlarını Dışa Aktar',
          documents,
          default_name
        )

      return false unless path

      path += '.json' unless File.extname(path).downcase == '.json'

      File.open(path, 'w:utf-8') do |file|
        file.write(
          JSON.pretty_generate(document)
        )
      end

      Sketchup.status_text =
        "Drone ayarları dışa aktarıldı: #{path}"

      true
    rescue StandardError => e
      UI.messagebox(
        "Drone ayarları dışa aktarılamadı:\n\n#{e.message}"
      )
      false
    end

    def self.import_dialog
      path =
        UI.openpanel(
          'Drone Ayarlarını İçe Aktar',
          nil,
          'JSON Dosyaları|*.json||'
        )

      return false unless path

      data =
        JSON.parse(
          File.read(path, encoding: 'UTF-8')
        )

      unless data.is_a?(Hash) &&
             data['settings'].is_a?(Hash)
        raise 'Geçerli bir Drone ayar dosyası değil.'
      end

      Settings.apply(data['settings'])

      DroneFlightRig.reload_live_settings
      FocusLock.refresh

      Sketchup.status_text =
        'Drone ayarları içe aktarıldı ve uygulandı.'

      true
    rescue JSON::ParserError
      UI.messagebox(
        'Seçilen JSON dosyası bozuk veya okunamıyor.'
      )
      false
    rescue StandardError => e
      UI.messagebox(
        "Drone ayarları içe aktarılamadı:\n\n#{e.message}"
      )
      false
    end
  end

  # ==========================================================
  # ODAK KİLİDİ
  #
  # Sadece Group / ComponentInstance hedeflenir.
  # Odak noktası, hedefin LOCAL bounding box'ında hesaplanıp
  # transformation ile dünya koordinatına çevrilir. Böylece döndürülmüş
  # modellerde yüzde mantığı modelin kendi eksenlerine göre çalışır.
  # ==========================================================
  module FocusLock
    @target = nil
    @point = nil
    @enabled = false

    def self.compatible_entity?(entity)
      entity.is_a?(Sketchup::Group) ||
        entity.is_a?(Sketchup::ComponentInstance)
    end

    def self.target
      valid? ? @target : nil
    end

    def self.enabled?
      @enabled && valid? && !@point.nil?
    end

    def self.valid?
      @target &&
        @target.respond_to?(:valid?) &&
        @target.valid?
    end

    def self.target_name
      return 'Yok' unless valid?

      name =
        @target.respond_to?(:name) ?
          @target.name.to_s.strip :
          ''

      if name.empty? &&
         @target.respond_to?(:definition)
        name =
          @target.definition.name.to_s.strip
      end

      name.empty? ? 'Seçili Model' : name
    end

    def self.assign(entity, activate = true)
      return false unless compatible_entity?(entity)
      return false unless entity.valid?

      @target = entity
      @enabled = activate
      refresh

      true
    end

    def self.clear
      @target = nil
      @point = nil
      @enabled = false
      true
    end

    def self.toggle
      return false unless valid?

      refresh if @point.nil?
      @enabled = !@enabled
      @enabled
    end

    def self.enable
      return false unless valid?

      refresh
      @enabled = true
      true
    end

    def self.disable
      @enabled = false
      true
    end

    def self.point
      return nil unless enabled?
      @point
    end

    def self.refresh
      unless valid?
        clear
        return nil
      end

      settings = Settings.all
      bounds = @target.definition.bounds

      min = bounds.min
      max = bounds.max

      x =
        min.x +
        ((max.x - min.x) * settings[:focus_x_pct] / 100.0) +
        settings[:focus_offset_x]

      y =
        min.y +
        ((max.y - min.y) * settings[:focus_y_pct] / 100.0) +
        settings[:focus_offset_y]

      z =
        min.z +
        ((max.z - min.z) * settings[:focus_z_pct] / 100.0) +
        settings[:focus_offset_z]

      local_point =
        Geom::Point3d.new(
          x,
          y,
          z
        )

      @point =
        local_point.transform(
          @target.transformation
        )

      @point
    rescue StandardError => e
      puts "[Drone] Odak noktasi hesaplanamadi: #{e.class}: #{e.message}"
      clear
      nil
    end
  end

  # ==========================================================
  # UÇUŞ KONTROLCÜSÜ
  # ==========================================================
  class FlightController
    attr_reader :running, :mode

    def initialize
      @pos =
        Geom::Point3d.new(
          START_X,
          START_Y,
          START_Z
        )

      @vel =
        Geom::Vector3d.new(
          0.0,
          0.0,
          0.0
        )

      @yaw = 0.0
      @pitch = 0.0

      # Odak kilidindeyken sağ analogun eklediği kadraj açısı.
      # Kilit ilk açıldığında sıfırdan başlar.
      @focus_yaw_offset = 0.0
      @focus_pitch_offset = 0.0
      @focus_was_active = false

      @timer_id = nil
      @running = false

      @last_time = nil
      @accumulator = 0.0

      @last_status_at = 0.0
      @last_camera_at = 0.0
      @last_camera_state = nil

      @last_a_count = nil
      @last_b_count = nil
      @last_y_count = nil
      @last_focus_count = nil

      reload_settings
    end

    def start
      return true if @running
      return false unless Receiver.start

      @running = true

      now =
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

      @last_time = now
      @accumulator = 0.0
      @last_camera_at = 0.0
      @last_camera_state = nil

      # Bridge yeniden başlayınca sayaçlar sıfırdan gelir; eski değerler
      # sahte "tuşa basıldı" (rota kaydı, fotoğraf, mod) üretmesin.
      @last_a_count = @last_b_count = @last_y_count = @last_focus_count = nil
      @last_x_count = @last_walk_count = @last_route_count = nil
      @in_tick = false

      update_camera(
        Sketchup.active_model.active_view,
        true,
        now
      )

      @timer_id =
        UI.start_timer(
          Performance.timer_interval,
          true
        ) do
          tick
        end

      true
    rescue StandardError => e
      puts "[Drone] Baslatma hatasi: #{e.class}: #{e.message}"
      stop
      false
    end

    def stop
      if @timer_id
        begin
          UI.stop_timer(@timer_id)
        rescue StandardError
        end
      end

      @timer_id = nil
      @running = false
      @last_time = nil
      @accumulator = 0.0

      true
    end

    def reload_settings
      settings = Settings.all

      @speed = settings[:speed]
      @vertical = settings[:vertical]
      @yaw_speed = settings[:yaw]
      @pitch_speed = settings[:pitch]
      @drag = settings[:drag]
      @deadzone = settings[:deadzone]
      @look_distance = settings[:look_distance]

      true
    end

    def reset_camera(view = nil)
      @pos =
        Geom::Point3d.new(
          START_X,
          START_Y,
          START_Z
        )

      @vel =
        Geom::Vector3d.new(
          0.0,
          0.0,
          0.0
        )

      @yaw = 0.0
      @pitch = 0.0

      @focus_yaw_offset = 0.0
      @focus_pitch_offset = 0.0
      @focus_was_active = false

      @accumulator = 0.0
      @last_camera_state = nil

      now =
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

      update_camera(
        view || Sketchup.active_model.active_view,
        true,
        now
      )

      true
    end

    def force_camera_refresh
      @last_camera_state = nil

      if @running && Sketchup.active_model
        now =
          Process.clock_gettime(
            Process::CLOCK_MONOTONIC
          )

        update_camera(
          Sketchup.active_model.active_view,
          true,
          now
        )
      end
    end

    private

    def tick
      return unless @running
      # Zamanlayıcı, açık bir messagebox sırasında tekrar ateşlenebilir.
      return if @in_tick
      @in_tick = true
      tick_owner = true

      model =
        Sketchup.active_model

      return unless model

      view =
        model.active_view

      now =
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

      dt =
        @last_time ?
          (now - @last_time) :
          Performance.timer_interval

      @last_time = now

      dt = Performance.timer_interval if dt <= 0.0
      dt = MAX_FRAME_DT if dt > MAX_FRAME_DT

      data =
        Receiver.get_data

      process_commands(
        data,
        view
      ) if data

      @accumulator += dt

      changed = false
      substeps = 0

      step = Performance.physics_step_size
      max_substeps = Performance.max_substeps

      while @accumulator >= step &&
            substeps < max_substeps

        changed =
          physics_step(
            data,
            step
          ) || changed

        @accumulator -= step
        substeps += 1
      end

      if substeps >= max_substeps
        @accumulator = 0.0
      end

      if changed &&
         (now - @last_camera_at) >= Performance.timer_interval * 0.5

        update_camera(
          view,
          false,
          now
        )
      end

      update_status(
        data,
        now
      )
    rescue StandardError => e
      Performance.log_once('Tick', e)
    ensure
      @in_tick = false if tick_owner
    end

    def process_commands(data, view)
      a = data['a_count']
      b = data['b_count']
      y = data['y_count']
      focus = data['focus_count']

      unless a.nil?
        a = a.to_i

        if !@last_a_count.nil? &&
           a != @last_a_count
          DroneFlightRig.add_waypoint_scene
        end

        @last_a_count = a
      end

      unless b.nil?
        b = b.to_i

        if !@last_b_count.nil? &&
           b != @last_b_count
          reset_camera(view)
        end

        @last_b_count = b
      end

      unless y.nil?
        y = y.to_i

        if !@last_y_count.nil? &&
           y != @last_y_count
          DroneFlightRig.capture_4k_snapshot(false)
        end

        @last_y_count = y
      end

      unless focus.nil?
        focus = focus.to_i

        if !@last_focus_count.nil? &&
           focus != @last_focus_count

          DroneFlightRig.gamepad_toggle_focus
          force_camera_refresh
        end

        @last_focus_count = focus
      end
    end

    def physics_step(data, step_seconds)
      frame_scale =
        step_seconds *
        REFERENCE_FPS

      old_x = @pos.x
      old_y = @pos.y
      old_z = @pos.z
      old_yaw = @yaw
      old_pitch = @pitch

      focus_point =
        FocusLock.point

      if data
        lx =
          apply_deadzone(
            safe_number(data['lx'])
          )

        ly =
          apply_deadzone(
            safe_number(data['ly'])
          )

        rx =
          apply_deadzone(
            safe_number(data['rx'])
          )

        ry =
          apply_deadzone(
            safe_number(data['ry'])
          )

        alt =
          apply_deadzone(
            safe_number(data['alt'])
          )

        yaw_button =
          apply_deadzone(
            safe_number(data['yaw'])
          )

        if focus_point
          # --------------------------------------------------
          # ODAK KİLİTLİ UÇUŞ
          #
          # LY  : modele yaklaş / uzaklaş
          # LX  : model çevresinde teğetsel yörünge
          # ALT : yükseklik
          # RX  : odak noktasına göre yatay kadraj açısı
          # RY  : odak noktasına göre dikey kadraj açısı
          #
          # Sağ analog artık kilitliyken de çalışır. Model odak
          # referansı olarak kalır; analog yalnızca sinematik
          # kadraj ofseti ekler.
          # --------------------------------------------------
          unless @focus_was_active
            @focus_yaw_offset = 0.0
            @focus_pitch_offset = 0.0
            @focus_was_active = true
          end

          dx =
            focus_point.x -
            @pos.x

          dy =
            focus_point.y -
            @pos.y

          dz =
            focus_point.z -
            @pos.z

          horizontal =
            Math.sqrt(
              (dx * dx) +
              (dy * dy)
            )

          if horizontal > 0.000001
            forward_x = dx / horizontal
            forward_y = dy / horizontal

            # Hedef +Y yönündeyken right = +X olacak şekilde.
            right_x = forward_y
            right_y = -forward_x

            move_x =
              (forward_x * ly) +
              (right_x * lx)

            move_y =
              (forward_y * ly) +
              (right_y * lx)

            @vel.x +=
              move_x *
              (0.3 * @speed) *
              frame_scale

            @vel.y +=
              move_y *
              (0.3 * @speed) *
              frame_scale

            base_yaw =
              Math.atan2(
                -dx,
                dy
              ) *
              180.0 /
              Math::PI

            base_pitch =
              Math.atan2(
                dz,
                horizontal
              ) *
              180.0 /
              Math::PI

            # Sağ analog, normal uçuşla aynı hissi koruyacak şekilde
            # odak doğrultusuna ek açı uygular.
            @focus_yaw_offset +=
              (
                -rx *
                @yaw_speed *
                0.8
              ) *
              frame_scale

            @focus_pitch_offset +=
              (
                ry *
                @pitch_speed
              ) *
              frame_scale

            # Dikey bakışta kameranın ters dönmesini önle.
            @focus_pitch_offset =
              [
                [
                  @focus_pitch_offset,
                  -85.0 - base_pitch
                ].max,
                85.0 - base_pitch
              ].min

            @yaw =
              (base_yaw + @focus_yaw_offset) %
              360.0

            @pitch =
              base_pitch +
              @focus_pitch_offset

            @pitch =
              [[@pitch, -85.0].max, 85.0].min
          end

          @vel.z +=
            alt *
            (0.4 * @vertical) *
            frame_scale
        else
          # Odak kilidinden çıkınca son kadraj açısını normal uçuşa
          # devret. Böylece kamera aniden hedef merkeze sıçramaz.
          @focus_was_active = false
          # --------------------------------------------------
          # NORMAL UÇUŞ
          # --------------------------------------------------
          @yaw +=
            (
              (yaw_button * @yaw_speed) -
              (rx * @yaw_speed * 0.8)
            ) *
            frame_scale

          @yaw %= 360.0

          @pitch +=
            (
              ry *
              @pitch_speed
            ) *
            frame_scale

          @pitch =
            [[@pitch, -85.0].max, 85.0].min

          yaw_rad =
            @yaw *
            Math::PI /
            180.0

          sin_yaw =
            Math.sin(yaw_rad)

          cos_yaw =
            Math.cos(yaw_rad)

          move_x =
            (-sin_yaw * ly) +
            ( cos_yaw * lx)

          move_y =
            ( cos_yaw * ly) +
            ( sin_yaw * lx)

          @vel.x +=
            move_x *
            (0.3 * @speed) *
            frame_scale

          @vel.y +=
            move_y *
            (0.3 * @speed) *
            frame_scale

          @vel.z +=
            alt *
            (0.4 * @vertical) *
            frame_scale
        end
      end

      drag_factor =
        @drag ** frame_scale

      @vel.x *= drag_factor
      @vel.y *= drag_factor
      @vel.z *= drag_factor

      @vel.x = 0.0 if @vel.x.abs < VELOCITY_EPSILON
      @vel.y = 0.0 if @vel.y.abs < VELOCITY_EPSILON
      @vel.z = 0.0 if @vel.z.abs < VELOCITY_EPSILON

      @pos.x +=
        @vel.x *
        frame_scale

      @pos.y +=
        @vel.y *
        frame_scale

      @pos.z +=
        @vel.z *
        frame_scale

      (
        (@pos.x - old_x).abs > CAMERA_EPSILON ||
        (@pos.y - old_y).abs > CAMERA_EPSILON ||
        (@pos.z - old_z).abs > CAMERA_EPSILON ||
        angle_difference(@yaw, old_yaw).abs > CAMERA_EPSILON ||
        (@pitch - old_pitch).abs > CAMERA_EPSILON
      )
    end

    def update_camera(view, force, now)
      return unless view

      focus_point =
        FocusLock.point

      # Odak noktası değiştirilmişse state'in içine de kat.
      focus_signature =
        focus_point ?
          [
            focus_point.x,
            focus_point.y,
            focus_point.z
          ] :
          nil

      state = [
        @pos.x,
        @pos.y,
        @pos.z,
        @yaw,
        @pitch,
        focus_signature
      ]

      unless force || @last_camera_state.nil?
        same =
          state == @last_camera_state

        return if same
      end

      # Hem normal uçuşta hem odak kilidinde kamera @yaw/@pitch
      # üzerinden kurulur. Odak modunda bu açı, kilit noktasına bakan
      # temel açı + sağ analog kadraj ofsetidir.
      yaw_rad =
        @yaw *
        Math::PI /
        180.0

      pitch_rad =
        @pitch *
        Math::PI /
        180.0

      cos_pitch =
        Math.cos(pitch_rad)

      target =
        Geom::Point3d.new(
          @pos.x +
          (
            -Math.sin(yaw_rad) *
            cos_pitch *
            @look_distance
          ),

          @pos.y +
          (
            Math.cos(yaw_rad) *
            cos_pitch *
            @look_distance
          ),

          @pos.z +
          (
            Math.sin(pitch_rad) *
            @look_distance
          )
        )

      camera =
        view.camera

      camera.perspective = true

      camera.set(
        @pos,
        target,
        Geom::Vector3d.new(
          0.0,
          0.0,
          1.0
        )
      )

      view.invalidate

      @last_camera_state = state
      @last_camera_at = now
    end

    def update_status(data, now)
      return if
        (now - @last_status_at) <
        STATUS_INTERVAL

      @last_status_at = now

      focus_text =
        if FocusLock.enabled?
          " | ODAK:#{FocusLock.target_name}"
        elsif FocusLock.target
          " | ODAK HAZIR:#{FocusLock.target_name}"
        else
          ''
        end

      if data
        Sketchup.status_text =
          "DRONE [#{data['source']}] | " \
          "Z:#{@pos.z.round(1)} " \
          "HIZ:#{@speed.round(2)}" \
          "#{focus_text}"
      else
        Sketchup.status_text =
          "OMNIFLY | Gamepad / UDP sinyali bekleniyor..." \
          "#{focus_text}"
      end
    end

    def safe_number(value)
      number =
        value.to_f

      number.finite? ?
        number :
        0.0
    end

    def apply_deadzone(value)
      v = value.to_f
      d = @deadzone

      return 0.0 if v.abs <= d

      if v > 0.0
        [
          [
            (v - d) /
            (1.0 - d),
            0.0
          ].max,
          1.0
        ].min
      else
        [
          [
            (v + d) /
            (1.0 - d),
            -1.0
          ].max,
          0.0
        ].min
      end
    end

    def angle_difference(a, b)
      ((a - b + 180.0) % 360.0) - 180.0
    end
  end

  # ==========================================================
  # PUBLIC API
  # ==========================================================
  def self.reload_live_settings
    @flight_controller.reload_settings if @flight_controller
  end

  def self.refresh_camera
    @flight_controller.force_camera_refresh if @flight_controller
  end

  def self.selected_focus_entity
    model =
      Sketchup.active_model

    return nil unless model

    selection =
      model.selection

    return nil unless selection.length == 1

    entity =
      selection.first

    FocusLock.compatible_entity?(entity) ?
      entity :
      nil
  end

  def self.assign_focus_from_selection(activate = true, show_error = true)
    entity =
      selected_focus_entity

    unless entity
      if show_error
        UI.messagebox(
          "Odak kilidi için SketchUp'ta yalnızca TEK bir Group veya Component seçin."
        )
      end

      return false
    end

    FocusLock.assign(
      entity,
      activate
    )

    refresh_camera

    Sketchup.status_text =
      "Odak hedefi: #{FocusLock.target_name}" \
      "#{activate ? ' | KİLİT AKTİF' : ''}"

    true
  end

  def self.toggle_focus
    if FocusLock.target
      enabled =
        FocusLock.toggle

      refresh_camera

      Sketchup.status_text =
        enabled ?
          "ODAK KİLİDİ AKTİF: #{FocusLock.target_name}" :
          "Odak kilidi kapalı. Hedef hazır: #{FocusLock.target_name}"

      return enabled
    end

    assign_focus_from_selection(
      true,
      true
    )
  end

  def self.gamepad_toggle_focus
    if FocusLock.target
      toggle_focus
      return
    end

    # İlk D-pad Sol basışında, önceden tek bir Group/Component
    # seçilmişse otomatik hedef olarak al.
    unless assign_focus_from_selection(true, false)
      Sketchup.status_text =
        'ODAK KİLİDİ: Önce tek bir Group/Component seçin.'
    end
  end

  def self.clear_focus
    name =
      FocusLock.target_name

    FocusLock.clear
    refresh_camera

    Sketchup.status_text =
      "Odak hedefi temizlendi: #{name}"
  end

  def self.toggle_flight
    model =
      Sketchup.active_model

    return unless model

    if @flight_controller &&
       @flight_controller.running

      @flight_controller.stop
      DroneFlightRig::BridgeLauncher.rev36_stop_if_idle

      Sketchup.status_text =
        'Drone Uçuşu Durduruldu. Gamepad Bridge kapatıldı.'

      return
    end

    @flight_controller ||=
      FlightController.new

    # Rev36: Bridge only starts when Drone mode is explicitly requested.
    DroneFlightRig::BridgeLauncher.rev30_ensure_started

    if @flight_controller.start
      Sketchup.status_text =
        'DRONE UÇUŞU AKTİF'
    else
      UI.messagebox(
        "Drone uçuşu başlatılamadı.\n\n" \
        "UDP 127.0.0.1:#{UDP_PORT} kontrol edin."
      )
    end
  end

  def self.open_settings
    if Settings.open_dialog
      reload_live_settings

      Sketchup.status_text =
        'Drone ayarları kalıcı olarak kaydedildi ve uygulandı.'
    end
  end

  def self.open_focus_settings
    if Settings.open_focus_dialog
      refresh_camera

      Sketchup.status_text =
        'Odak noktası ayarları kaydedildi ve uygulandı.'
    end
  end

  def self.add_waypoint_scene
    model =
      Sketchup.active_model

    return unless model

    name =
      "Drone_Rotasi_#{model.pages.count + 1}"

    page =
      model.pages.add(name)

    page.update(PAGE_USE_CAMERA)

    Sketchup.status_text =
      "Sahne kaydedildi: #{name}"
  end

  # interactive=false: gamepad tetiklemesi; pencere açmaz, güvenli kalite.
  def self.capture_4k_snapshot(interactive = true)
    model =
      Sketchup.active_model

    return unless model
    return if defined?(PhotoSphere) && PhotoSphere.capturing?

    level =
      if interactive
        Performance.choose_level(:snapshot, 'OmniFly - Fotoğraf Kalitesi')
      else
        Performance.safe_level
      end
    return unless level

    width, height = Performance.spec(level)[:snapshot]
    home = ENV['USERPROFILE'] || ENV['HOME'] || Dir.home
    desktop = File.join(home, 'Desktop')
    desktop = File.join(home, 'Masaüstü') unless File.directory?(desktop)
    FileUtils.mkdir_p(desktop) unless File.directory?(desktop)

    file = File.join(
      desktop,
      "Drone_Capture_#{Time.now.strftime('%Y%m%d_%H%M%S_%L')}_#{width}x#{height}.png"
    )

    DroneFlightRig::CrashWatch.begin('Fotoğraf', level)
    begin
      saved = model.active_view.write_image(
        filename: file,
        width: width,
        height: height,
        antialias: Performance.spec(level)[:antialias]
      )
    ensure
      DroneFlightRig::CrashWatch.finish
    end
    raise 'SketchUp görüntüyü yazamadı.' unless saved

    Sketchup.status_text = "Görüntü kaydedildi: #{file}"
  rescue StandardError => e
    Performance.log_once('Fotoğraf', e)
    if interactive
      UI.messagebox("Görüntü alınamadı:\n\n#{e.message}")
    else
      Sketchup.status_text = "Görüntü alınamadı: #{e.message}"
    end
  end

  def self.reset_to_origin
    model =
      Sketchup.active_model

    return unless model

    if @flight_controller &&
       @flight_controller.running

      @flight_controller.reset_camera(
        model.active_view
      )
    else
      model.active_view.camera.set(
        Geom::Point3d.new(
          START_X,
          START_Y,
          START_Z
        ),

        Geom::Point3d.new(
          START_X,
          START_Y + 500.0,
          START_Z
        ),

        Geom::Vector3d.new(
          0.0,
          0.0,
          1.0
        )
      )

      model.active_view.invalidate
    end

    Sketchup.status_text =
      'Kamera başlangıç noktasına döndürüldü.'
  end


  # ==========================================================
  # REV25 - KONTROLCU PROFILI / TUŞ ATAMA
  # ==========================================================
  module ControllerProfile
    SECTION = 'DroneFlightRigControllerRev25'.freeze

    AXIS_OPTIONS = [
      ['X Ekseni', 'x'],
      ['Y Ekseni', 'y'],
      ['Z Ekseni', 'z'],
      ['R Ekseni', 'r'],
      ['U Ekseni', 'u'],
      ['V Ekseni', 'v'],
      ['Z / U Otomatik', 'auto_zu'],
      ['R / V Otomatik', 'auto_rv']
    ].freeze

    BUTTON_OPTIONS = (1..16).map { |i| ["Tuş #{i}", "button_#{i}"] }.freeze +
      [
        ['D-Pad Yukarı', 'dpad_up'],
        ['D-Pad Aşağı', 'dpad_down'],
        ['D-Pad Sol', 'dpad_left'],
        ['D-Pad Sağ', 'dpad_right'],
        ['Boş', 'none']
      ]

    DEFAULTS = {
      'move_x'       => 'x',
      'move_x_inv'   => false,
      'move_y'       => 'y',
      'move_y_inv'   => true,
      'look_x'       => 'auto_zu',
      'look_x_inv'   => false,
      'look_y'       => 'auto_rv',
      'look_y_inv'   => true,

      'yaw_left'     => 'button_5',
      'yaw_right'    => 'button_6',
      'alt_down'     => 'button_7',
      'alt_up'       => 'button_8',
      'run'          => 'button_8',

      'scene'        => 'button_1',
      'reset'        => 'button_2',
      'jump'         => 'button_3',
      'snapshot'     => 'button_4',

      'focus'        => 'dpad_left',
      'mode'         => 'dpad_up',
      'route'        => 'dpad_right'
    }.freeze

    @dialog = nil
    @poll_timer = nil

    # Kayıt JSON dosyasında tutulur. SketchUp read_default, tırnak içeren
    # metni eval ederken SyntaxError verdiği için registry kullanılmaz.
    MAPPING_FILE = 'controller_mapping.json'.freeze

    def self.sanitize(data)
      axes = AXIS_OPTIONS.map(&:last)
      buttons = BUTTON_OPTIONS.map(&:last)
      DEFAULTS.each_with_object({}) do |(key, default), out|
        value = data.key?(key) ? data[key] : default
        valid =
          if key.end_with?('_inv')
            value == true || value == false
          elsif %w[move_x move_y look_x look_y].include?(key)
            axes.include?(value)
          else
            buttons.include?(value)
          end
        out[key] = valid ? value : default
      end.freeze
    end

    def self.read
      @cache ||= sanitize(Performance.load_json(MAPPING_FILE))
    end

    def self.write(mapping)
      @cache = sanitize(mapping.is_a?(Hash) ? mapping : {})
      unless Performance.save_json(MAPPING_FILE, @cache)
        raise 'Kontrolcü ayar dosyası yazılamadı.'
      end
      @cache
    end

    def self.reset!
      write(DEFAULTS)
    end

    def self.axis_value(raw, source)
      axes = raw['axes'] || {}

      case source.to_s
      when 'auto_zu'
        z = axes['z'].to_f
        u = axes['u'].to_f
        z.abs >= u.abs ? z : u
      when 'auto_rv'
        r = axes['r'].to_f
        v = axes['v'].to_f
        r.abs >= v.abs ? r : v
      else
        axes[source.to_s].to_f
      end
    end

    def self.button_pressed(raw, source)
      source = source.to_s
      return false if source == 'none' || source.empty?

      if source.start_with?('button_')
        index = source.split('_').last.to_i
        pressed = raw['button_pressed'] || {}
        return pressed[index.to_s] == true
      end

      dpad = raw['dpad_pressed'] || {}
      dpad[source] == true
    end

    def self.button_count(raw, source)
      source = source.to_s
      return 0 if source == 'none' || source.empty?

      if source.start_with?('button_')
        index = source.split('_').last.to_i
        counts = raw['button_counts'] || {}
        return counts[index.to_s].to_i
      end

      counts = raw['dpad_counts'] || {}
      counts[source].to_i
    end

    def self.apply(raw)
      return raw unless raw.is_a?(Hash)
      return raw unless raw['axes'].is_a?(Hash)

      m = read
      out = raw.dup

      lx = axis_value(raw, m['move_x'])
      ly = axis_value(raw, m['move_y'])
      rx = axis_value(raw, m['look_x'])
      ry = axis_value(raw, m['look_y'])

      lx = -lx if m['move_x_inv']
      ly = -ly if m['move_y_inv']
      rx = -rx if m['look_x_inv']
      ry = -ry if m['look_y_inv']

      out['lx'] = lx
      out['ly'] = ly
      out['rx'] = rx
      out['ry'] = ry

      yaw = 0.0
      yaw += 1.0 if button_pressed(raw, m['yaw_left'])
      yaw -= 1.0 if button_pressed(raw, m['yaw_right'])

      alt = 0.0
      alt -= 1.0 if button_pressed(raw, m['alt_down'])
      alt += 1.0 if button_pressed(raw, m['alt_up'])

      out['yaw'] = [[yaw, -1.0].max, 1.0].min
      out['alt'] = [[alt, -1.0].max, 1.0].min

      # Mevcut uçuş motoruna dokunmamak için semantik sayaçlar eski alan
      # adlarına çevrilir. Böylece her marka kontrolcü aynı Ruby motorunu kullanır.
      out['a_count']     = button_count(raw, m['scene'])
      out['b_count']     = button_count(raw, m['reset'])
      out['x_count']     = button_count(raw, m['jump'])
      out['y_count']     = button_count(raw, m['snapshot'])
      out['focus_count'] = button_count(raw, m['focus'])
      out['walk_count']  = button_count(raw, m['mode'])
      out['route_count'] = button_count(raw, m['route'])

      out['btn_a'] = button_pressed(raw, m['scene'])
      out['btn_b'] = button_pressed(raw, m['reset'])
      out['btn_x'] = button_pressed(raw, m['jump'])
      out['btn_y'] = button_pressed(raw, m['snapshot'])

      # Walk modunun mevcut R2 koşu mantığı bu semantik alandan beslenir.
      out['r2_pressed'] = button_pressed(raw, m['run'])
      out['l2_pressed'] = button_pressed(raw, m['alt_down'])

      out
    end

    def self.options_html(options, selected)
      options.map { |label, value|
        sel = value == selected ? ' selected' : ''
        %Q{<option value="#{value}"#{sel}>#{label}</option>}
      }.join
    end

    def self.open_dialog
      mapping = read

      # Rev36: opening the tester is an explicit request to access the gamepad.
      DroneFlightRig::BridgeLauncher.rev30_ensure_started

      if @dialog && @dialog.visible?
        @dialog.bring_to_front
        return
      end

      @dialog =
        UI::HtmlDialog.new(
          dialog_title: 'OmniFly - Kontrolcü Düzeni',
          preferences_key: 'DroneFPVControllerRev25',
          scrollable: true,
          resizable: true,
          width: 1040,
          height: 760,
          min_width: 820,
          min_height: 620,
          style: UI::HtmlDialog::STYLE_DIALOG
        )

      axes_json = JSON.generate(AXIS_OPTIONS)
      buttons_json = JSON.generate(BUTTON_OPTIONS)
      mapping_json = JSON.generate(mapping)

      html = <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <style>
            *{box-sizing:border-box}
            body{margin:0;background:#0c1117;color:#e9eef5;font-family:"Segoe UI",Arial,sans-serif}
            .bar{height:46px;background:#06090c;border-bottom:1px solid #1a222c;padding:0 22px;display:flex;align-items:center;justify-content:space-between}
            .bar b{font-size:14px}
            .device{color:#9ca9b8;font-size:12px}
            .wrap{padding:18px}
            .title{text-align:center;margin:5px 0 14px;font-size:22px;font-weight:650}
            .controller{position:relative;margin:0 auto 20px;max-width:820px;height:330px}
            .shell{position:absolute;left:13%;right:13%;top:24px;height:240px;border:4px solid #d9dee5;border-radius:95px 95px 120px 120px;opacity:.95}
            .mid{position:absolute;left:35%;right:35%;top:55px;height:82px;border:3px solid #bac3ce;border-radius:14px}
            .stick{position:absolute;width:74px;height:74px;border:3px solid #dbe1e8;border-radius:50%;top:160px}
            .stick:after{content:"";position:absolute;inset:11px;border:2px solid #8c99a7;border-radius:50%}
            .stick.left{left:31%}.stick.right{right:31%}
            .face{position:absolute;right:23%;top:65px;width:125px;height:125px}
            .face span{position:absolute;width:42px;height:42px;border:3px solid #dbe1e8;border-radius:50%;display:flex;align-items:center;justify-content:center;font-size:18px;font-weight:700}
            .face .y{left:42px}.face .x{left:0;top:40px}.face .b{right:0;top:40px}.face .a{left:42px;bottom:0}
            .dpad{position:absolute;left:22%;top:82px;width:100px;height:100px}
            .dpad:before,.dpad:after{content:"";position:absolute;background:#151d26;border:3px solid #dbe1e8;border-radius:9px}
            .dpad:before{left:34px;top:0;width:32px;height:100px}.dpad:after{left:0;top:34px;width:100px;height:32px}
            .live{position:absolute;left:50%;bottom:0;transform:translateX(-50%);min-width:360px;background:#141b24;border:1px solid #2b3745;border-radius:10px;padding:9px 14px;text-align:center;color:#aeb9c7;font-size:12px}
            .live strong{color:#fff}
            .grid{display:grid;grid-template-columns:repeat(2,minmax(320px,1fr));gap:12px;max-width:980px;margin:auto}
            .group{background:#151c25;border:1px solid #293543;border-radius:12px;padding:13px}
            .group h3{margin:0 0 10px;font-size:13px;color:#b9c7d7;text-transform:uppercase;letter-spacing:.7px}
            .row{display:grid;grid-template-columns:150px 1fr auto;gap:9px;align-items:center;margin:8px 0}
            .row label{font-size:13px}
            select{width:100%;padding:8px 9px;background:#222b36;color:#edf2f7;border:1px solid #3a4655;border-radius:7px}
            .inv{font-size:11px;color:#9eabb9;white-space:nowrap}
            input[type=checkbox]{vertical-align:middle}
            .footer{position:sticky;bottom:0;margin-top:18px;background:#0b1016;border-top:1px solid #27313d;padding:12px 18px;display:flex;justify-content:space-between;align-items:center}
            button{border:0;border-radius:8px;padding:10px 16px;font-weight:650;cursor:pointer}
            #reset{background:#303945;color:#e4ebf3}.save{background:#178bd3;color:white}
            .hint{font-size:11px;color:#8794a3}
            .face span.active{background:#4da3df;color:white;box-shadow:0 0 0 3px rgba(77,163,223,.18)}
            .stick{transition:transform .035s linear}
            .dpad.active{filter:drop-shadow(0 0 7px #4da3df)}
            .triggerbar{position:absolute;top:17px;width:120px;height:9px;background:#222b36;border:1px solid #52606f;border-radius:7px;overflow:hidden}
            .triggerbar.left{left:20%}.triggerbar.right{right:20%}
            .triggerbar i{display:block;height:100%;width:0;background:#4da3df}
            @media(max-width:850px){.grid{grid-template-columns:1fr}.controller{height:280px}.shell{left:6%;right:6%;transform:scale(.9)}}
          </style>
        </head>
        <body>
          <div class="bar">
            <b>🎮 Kontrolcü Düzeni</b>
            <span class="device" id="device">Aygıt bekleniyor…</span>
          </div>

          <div class="wrap">
            <div class="title">Her kontrolcü için kendi düzenini oluştur</div>

            <div class="controller">
              <div class="shell"></div><div class="triggerbar left"><i id="triggerL"></i></div><div class="triggerbar right"><i id="triggerR"></i></div>
              <div class="mid"></div>
              <div class="dpad" id="pad"></div>
              <div class="stick left" id="stickL"></div>
              <div class="stick right" id="stickR"></div>
              <div class="face">
                <span class="y" id="faceY">Y</span><span class="x" id="faceX">X</span>
                <span class="b" id="faceB">B</span><span class="a" id="faceA">A</span>
              </div>
              <div class="live" id="live">Ham giriş bekleniyor…</div>
            </div>

            <div class="grid">
              <div class="group">
                <h3>Analog Eksenler</h3>
                <div class="row"><label>İleri / Geri</label><select id="move_y"></select><span class="inv"><input id="move_y_inv" type="checkbox"> Ters</span></div>
                <div class="row"><label>Sağ / Sol</label><select id="move_x"></select><span class="inv"><input id="move_x_inv" type="checkbox"> Ters</span></div>
                <div class="row"><label>Kamera Yaw</label><select id="look_x"></select><span class="inv"><input id="look_x_inv" type="checkbox"> Ters</span></div>
                <div class="row"><label>Kamera Pitch</label><select id="look_y"></select><span class="inv"><input id="look_y_inv" type="checkbox"> Ters</span></div>
              </div>

              <div class="group">
                <h3>Uçuş Kontrolleri</h3>
                <div class="row"><label>Yaw Sol</label><select id="yaw_left"></select><span></span></div>
                <div class="row"><label>Yaw Sağ</label><select id="yaw_right"></select><span></span></div>
                <div class="row"><label>İrtifa Aşağı</label><select id="alt_down"></select><span></span></div>
                <div class="row"><label>İrtifa Yukarı</label><select id="alt_up"></select><span></span></div>
                <div class="row"><label>Yürüyüşte Koş</label><select id="run"></select><span></span></div>
              </div>

              <div class="group">
                <h3>Komut Tuşları</h3>
                <div class="row"><label>Scene Kaydet</label><select id="scene"></select><span></span></div>
                <div class="row"><label>Kamera Reset</label><select id="reset_action"></select><span></span></div>
                <div class="row"><label>Zıplama</label><select id="jump"></select><span></span></div>
                <div class="row"><label>4K Görüntü</label><select id="snapshot"></select><span></span></div>
              </div>

              <div class="group">
                <h3>D-Pad / Modlar</h3>
                <div class="row"><label>Odak Kilidi</label><select id="focus"></select><span></span></div>
                <div class="row"><label>Drone / Walk</label><select id="mode"></select><span></span></div>
                <div class="row"><label>Rota Kaydı</label><select id="route"></select><span></span></div>
              </div>
            </div>
          </div>

          <div class="footer">
            <div>
              <div class="hint">Ayarlar SketchUp'ta kalıcı saklanır. Bridge'i yeniden başlatmak gerekmez.</div>
            </div>
            <div>
              <button id="reset">Varsayılana Dön</button>
              <button class="save" id="save">Kaydet ve Uygula</button>
            </div>
          </div>

          <script>
            const axisOptions=#{axes_json};
            const buttonOptions=#{buttons_json};
            let mapping=#{mapping_json};

            const axisIds=['move_x','move_y','look_x','look_y'];
            const buttonIds=['yaw_left','yaw_right','alt_down','alt_up','run','scene','reset_action','jump','snapshot','focus','mode','route'];

            function fill(id, options, selected){
              const el=document.getElementById(id);
              el.innerHTML='';
              options.forEach(([label,value])=>{
                const o=document.createElement('option');
                o.value=value;o.textContent=label;
                if(value===selected)o.selected=true;
                el.appendChild(o);
              });
            }

            function load(m){
              fill('move_x',axisOptions,m.move_x);
              fill('move_y',axisOptions,m.move_y);
              fill('look_x',axisOptions,m.look_x);
              fill('look_y',axisOptions,m.look_y);

              fill('yaw_left',buttonOptions,m.yaw_left);
              fill('yaw_right',buttonOptions,m.yaw_right);
              fill('alt_down',buttonOptions,m.alt_down);
              fill('alt_up',buttonOptions,m.alt_up);
              fill('run',buttonOptions,m.run);
              fill('scene',buttonOptions,m.scene);
              fill('reset_action',buttonOptions,m.reset);
              fill('jump',buttonOptions,m.jump);
              fill('snapshot',buttonOptions,m.snapshot);
              fill('focus',buttonOptions,m.focus);
              fill('mode',buttonOptions,m.mode);
              fill('route',buttonOptions,m.route);

              ['move_x','move_y','look_x','look_y'].forEach(id=>{
                document.getElementById(id+'_inv').checked=!!m[id+'_inv'];
              });
            }

            function collect(){
              const m={};
              axisIds.forEach(id=>{
                m[id]=document.getElementById(id).value;
                m[id+'_inv']=document.getElementById(id+'_inv').checked;
              });

              buttonIds.forEach(id=>{
                const key=id==='reset_action'?'reset':id;
                m[key]=document.getElementById(id).value;
              });
              return m;
            }

            window.updateControllerState=function(state){
              if(!state)return;
              document.getElementById('device').textContent=state.source||'Gamepad';
              const a=state.axes||{}, bp=state.button_pressed||{}, dp=state.dpad_pressed||{};
              const pressed=Object.entries(bp).filter(([k,v])=>v).map(([k])=>'T'+k);
              const d=Object.entries(dp).filter(([k,v])=>v).map(([k])=>k.replace('dpad_','D-'));
              [['faceA','1'],['faceB','2'],['faceX','3'],['faceY','4']].forEach(([id,k])=>{
                const el=document.getElementById(id); if(el) el.classList.toggle('active',!!bp[k]);
              });
              const pad=document.getElementById('pad');
              if(pad) pad.classList.toggle('active',Object.values(dp).some(Boolean));
              const sx=Math.max(-1,Math.min(1,+a.x||0)), sy=Math.max(-1,Math.min(1,+a.y||0));
              const rx=Math.max(-1,Math.min(1,(Math.abs(+a.z||0)>=Math.abs(+a.u||0)?+a.z:+a.u)||0));
              const ry=Math.max(-1,Math.min(1,(Math.abs(+a.r||0)>=Math.abs(+a.v||0)?+a.r:+a.v)||0));
              document.getElementById('stickL').style.transform=`translate(${sx*16}px,${sy*16}px)`;
              document.getElementById('stickR').style.transform=`translate(${rx*16}px,${ry*16}px)`;
              document.getElementById('triggerL').style.width=(bp['7']?100:0)+'%';
              document.getElementById('triggerR').style.width=(bp['8']?100:0)+'%';
              document.getElementById('live').innerHTML=
                `<strong>X ${(+a.x||0).toFixed(2)} &nbsp; Y ${(+a.y||0).toFixed(2)} &nbsp; Z ${(+a.z||0).toFixed(2)} &nbsp; R ${(+a.r||0).toFixed(2)} &nbsp; U ${(+a.u||0).toFixed(2)} &nbsp; V ${(+a.v||0).toFixed(2)}</strong><br>${[...pressed,...d].join(' • ')||'Tuş basılı değil'} &nbsp; • &nbsp; TEST MODU`;
            };

            document.getElementById('save').onclick=()=>sketchup.controller_save(JSON.stringify(collect()));
            document.getElementById('reset').onclick=()=>sketchup.controller_reset();
            load(mapping);
            setInterval(()=>sketchup.controller_status(),140);
          </script>
        </body>
        </html>
      HTML

      @dialog.set_html(html)

      @dialog.add_action_callback('controller_save') do |_ctx, payload|
        begin
          parsed = JSON.parse(payload.to_s)
          write(parsed)
          Sketchup.status_text = '🎮 Kontrolcü düzeni kaydedildi ve anında uygulandı.'
        rescue StandardError => e
          UI.messagebox("Kontrolcü ayarları kaydedilemedi:\n\n#{e.message}")
        end
      end

      @dialog.add_action_callback('controller_reset') do |_ctx|
        reset!
        @dialog.execute_script("load(#{JSON.generate(read)});")
        Sketchup.status_text = '🎮 Kontrolcü düzeni varsayılan SG-300 ayarlarına döndürüldü.'
      end

      @dialog.add_action_callback('controller_status') do |_ctx|
        begin
          raw = Receiver.rev25_raw_state
          if raw && @dialog && @dialog.visible?
            @dialog.execute_script(
              "window.updateControllerState(#{JSON.generate(raw)});"
            )
          end
        rescue StandardError
        end
      end

      @dialog.set_on_closed do
        @dialog = nil
      end

      @dialog.show
    end
  end

  # ==========================================================
  # REV25 - BRIDGE EXE OTOMATIK BASLATICI
  # ==========================================================
  module BridgeLauncher
    @pid = nil

    def self.exe_path
      File.join(
        File.dirname(__FILE__),
        'bin',
        'DroneBridge',
        'DroneBridge.exe'
      )
    end

    def self.start
      path = exe_path
      return false unless File.file?(path)

      # DroneBridge.exe kendi tarafında single-instance mutex kullanır.
      begin
        @pid =
          Process.spawn(
            path,
            chdir: File.dirname(path)
          )

        Process.detach(@pid)
        true
      rescue StandardError => e
        puts "[Drone][BridgeLauncher] #{e.class}: #{e.message}"
        false
      end
    end
  end

  # Receiver raw paketi saklar; uçuş motoruna ise kullanıcı profilinden
  # geçirilmiş semantik veriyi verir.
  module Receiver
    class << self
      unless method_defined?(:rev25_original_get_data)
        alias_method :rev25_original_get_data, :get_data
      end

      def get_data
        raw = rev25_original_get_data
        if raw
          @rev25_raw_state = raw
          @rev25_raw_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        mapped = raw ? DroneFlightRig::ControllerProfile.apply(raw) : nil
        return mapped unless mapped

        if DroneFlightRig::ControllerProfile.test_mode?
          # Panel açıkken ham veri panelde canlı kalır; SketchUp'a komut gitmez.
          mapped['lx']=mapped['ly']=mapped['rx']=mapped['ry']=0.0
          mapped['yaw']=mapped['alt']=0.0
          mapped['btn_a']=mapped['btn_b']=mapped['btn_x']=mapped['btn_y']=false
          mapped['r2_pressed']=mapped['l2_pressed']=false

          # Panel açıldığı anda sayaç bazlarını sürekli güncel tutuyoruz.
          # Kapanınca eski basışlar yeni komut gibi algılanmaz.
          @rev26_hold_counts ||= {}
          %w[a b x y focus walk route].each do |name|
            key = "#{name}_count"
            @rev26_hold_counts[key] = mapped[key].to_i
            mapped[key] = @rev26_hold_counts[key]
          end
        else
          @rev26_hold_counts = nil
        end
        mapped
      end

      # Eski paket "bridge çalışıyor" sanılmasın diye 1 sn sonra geçersiz.
      def rev25_raw_state
        return nil unless @rev25_raw_state && @rev25_raw_at
        age = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @rev25_raw_at
        age < 1.0 ? @rev25_raw_state : nil
      end

      def rev25_clear_raw_state
        @rev25_raw_state = nil
        @rev25_raw_at = nil
      end
    end
  end

  # ==========================================================
  # UI
  # ==========================================================
  Settings.migrate!

  unless file_loaded?(__FILE__)
    icon_dir =
      File.join(
        File.dirname(__FILE__),
        'drone_flight_rig_icons'
      )

    toolbar =
      UI::Toolbar.new(
        'OmniFly'
      )

    cmd_fly =
      UI::Command.new(
        'Drone Uçuşu'
      ) {
        DroneFlightRig.toggle_flight
      }

    cmd_fly.small_icon =
      File.join(icon_dir, 'drone.svg')

    cmd_fly.large_icon =
      cmd_fly.small_icon

    cmd_fly.tooltip =
      'Drone Uçuşu'

    toolbar.add_item(cmd_fly)

    cmd_focus =
      UI::Command.new(
        'Odak Kilidi'
      ) {
        # Seçim varsa onu hedefe ata ve aktif et.
        # Seçim yoksa mevcut hedefi aç/kapat.
        if DroneFlightRig.selected_focus_entity
          DroneFlightRig.assign_focus_from_selection(true, true)
        else
          DroneFlightRig.toggle_focus
        end
      }

    cmd_focus.small_icon =
      File.join(icon_dir, 'focus_lock.svg')

    cmd_focus.large_icon =
      cmd_focus.small_icon

    cmd_focus.tooltip =
      'Odak Kilidi'

    toolbar.add_item(cmd_focus)

    cmd_route =
      UI::Command.new(
        'Rota Kaydını Başlat / Bitir'
      ) {
        DroneFlightRig.toggle_route_recording
      }

    cmd_route.small_icon =
      File.join(icon_dir, 'route_record.svg')

    cmd_route.large_icon =
      cmd_route.small_icon

    cmd_route.tooltip =
      'Rota Kaydı'

    toolbar.add_item(cmd_route)

    cmd_auto_cinematic =
      UI::Command.new(
        'Auto Cinematic'
      ) {
        DroneFlightRig.open_auto_cinematic
      }

    cmd_auto_cinematic.small_icon =
      File.join(icon_dir, 'auto_cinematic.svg')

    cmd_auto_cinematic.large_icon =
      cmd_auto_cinematic.small_icon

    cmd_auto_cinematic.tooltip =
      'Auto Cinematic'

    toolbar.add_item(cmd_auto_cinematic)

    cmd_smooth_preview =
      UI::Command.new(
        'Pürüzsüz Rota Önizleme'
      ) {
        unless DroneFlightRig::SmoothRoutePreview.toggle
          DroneFlightRig::Guard.message(
            "Önizlenecek rota yok.\n\nÖnce bir Auto Cinematic rota oluştur."
          )
        end
      }
    cmd_smooth_preview.set_validation_proc {
      DroneFlightRig::SmoothRoutePreview.playing? ? MF_CHECKED : MF_UNCHECKED
    }

    cmd_smooth_preview.small_icon =
      File.join(icon_dir, 'smooth_preview.svg')

    cmd_smooth_preview.large_icon =
      cmd_smooth_preview.small_icon

    cmd_smooth_preview.tooltip =
      'Pürüzsüz Önizleme'

    toolbar.add_item(cmd_smooth_preview)

    cmd_route_clear =
      UI::Command.new(
        'Tüm Scene ve Rotaları Sil'
      ) {
        DroneFlightRig.clear_all_scenes_and_routes
      }

    cmd_route_clear.small_icon =
      File.join(icon_dir, 'route_clear.svg')

    cmd_route_clear.large_icon =
      cmd_route_clear.small_icon

    cmd_route_clear.tooltip =
      'Rotaları Temizle'

    toolbar.add_item(cmd_route_clear)

    cmd_scene =
      UI::Command.new(
        'Sahne Kaydet'
      ) {
        DroneFlightRig.add_waypoint_scene
      }

    cmd_scene.small_icon =
      File.join(icon_dir, 'scene.svg')

    cmd_scene.large_icon =
      cmd_scene.small_icon

    cmd_scene.tooltip =
      'Scene Kaydet'

    toolbar.add_item(cmd_scene)

    cmd_shot =
      UI::Command.new(
        '4K Fotoğraf Al'
      ) {
        DroneFlightRig.capture_4k_snapshot
      }

    cmd_shot.small_icon =
      File.join(icon_dir, 'shot.svg')

    cmd_shot.large_icon =
      cmd_shot.small_icon

    cmd_shot.tooltip =
      '4K Fotoğraf'

    toolbar.add_item(cmd_shot)

    cmd_reset =
      UI::Command.new(
        'Orijine Dön'
      ) {
        DroneFlightRig.reset_to_origin
      }

    cmd_reset.small_icon =
      File.join(icon_dir, 'reset.svg')

    cmd_reset.large_icon =
      cmd_reset.small_icon

    cmd_reset.tooltip =
      'Orijine Dön'

    toolbar.add_item(cmd_reset)

    cmd_pano_place =
      UI::Command.new(
        '360 Kamera Yerleştir'
      ) {
        DroneFlightRig::PhotoSphere.place_camera
      }

    cmd_pano_place.small_icon =
      File.join(icon_dir, 'pano_camera.svg')
    cmd_pano_place.large_icon = cmd_pano_place.small_icon
    cmd_pano_place.tooltip =
      '360 Kamera'
    toolbar.add_item(cmd_pano_place)

    cmd_pano_capture =
      UI::Command.new(
        '360 PhotoSphere Oluştur'
      ) {
        DroneFlightRig::PhotoSphere.capture
      }

    cmd_pano_capture.small_icon =
      File.join(icon_dir, 'pano_capture.svg')
    cmd_pano_capture.large_icon = cmd_pano_capture.small_icon
    cmd_pano_capture.tooltip =
      '360 PhotoSphere'
    toolbar.add_item(cmd_pano_capture)

    cmd_pano_view =
      UI::Command.new(
        '360 PhotoSphere Görüntüle'
      ) {
        DroneFlightRig::PhotoSphere.open_viewer
      }

    cmd_pano_view.small_icon =
      File.join(icon_dir, 'pano_viewer.svg')
    cmd_pano_view.large_icon = cmd_pano_view.small_icon
    cmd_pano_view.tooltip =
      '360 Görüntüleyici'
    toolbar.add_item(cmd_pano_view)

    cmd_controller =
      UI::Command.new(
        'Kontrolcü Düzeni'
      ) {
        DroneFlightRig::ControllerProfile.open_dialog
      }

    cmd_controller.small_icon =
      File.join(icon_dir, 'controller.svg')

    cmd_controller.large_icon =
      cmd_controller.small_icon

    cmd_controller.tooltip =
      'Kontrolcü Düzeni'

    toolbar.add_item(cmd_controller)

    cmd_help =
      UI::Command.new(
        'Araç Rehberi'
      ) {
        DroneFlightRig::ToolHelpRev33.open
      }

    cmd_help.small_icon =
      File.join(icon_dir, 'help.svg')

    cmd_help.large_icon =
      cmd_help.small_icon

    cmd_help.tooltip =
      'Araç Rehberi'

    toolbar.add_item(cmd_help)

    cmd_settings =
      UI::Command.new(
        'Drone Ayarları'
      ) {
        DroneFlightRig.open_settings
      }

    cmd_settings.small_icon =
      File.join(icon_dir, 'settings.svg')

    cmd_settings.large_icon =
      cmd_settings.small_icon

    cmd_settings.tooltip =
      'Ayarlar'

    toolbar.add_item(cmd_settings)

    toolbar.show

    menu =
      UI.menu('Extensions').add_submenu(
        'OmniFly'
      )

    menu.add_item(cmd_fly)
    menu.add_separator

    focus_menu =
      menu.add_submenu(
        'Odak Kilidi'
      )

    focus_menu.add_item(
      'Seçili Modele Kilit Ata ve Aç'
    ) {
      DroneFlightRig.assign_focus_from_selection(true, true)
    }

    focus_menu.add_item(
      'Kilidi Aç / Kapat'
    ) {
      DroneFlightRig.toggle_focus
    }

    focus_menu.add_item(
      'Odak Hedefini Temizle'
    ) {
      DroneFlightRig.clear_focus
    }

    route_menu =
      menu.add_submenu(
        'Rota Kaydı ve Otomatik Scene'
      )

    route_menu.add_item(cmd_route)
    route_menu.add_item(cmd_auto_cinematic)
    route_menu.add_item(cmd_smooth_preview)
    route_menu.add_separator

    route_menu.add_item(
      'Tüm Scene ve Rotaları Sil'
    ) {
      DroneFlightRig.clear_all_scenes_and_routes
    }

    photosphere_menu =
      menu.add_submenu(
        '360 PhotoSphere'
      )

    photosphere_menu.add_item(cmd_pano_place)
    photosphere_menu.add_item(cmd_pano_capture)
    photosphere_menu.add_item(cmd_pano_view)

    menu.add_separator
    menu.add_item(cmd_scene)
    menu.add_item(cmd_shot)
    menu.add_item(cmd_reset)

    menu.add_separator
    menu.add_item(cmd_help)

    # Rev36.2: bütün eklenti ayarları tek başlık altında.
    settings_menu = menu.add_submenu('Ayarlar')
    settings_menu.add_item(cmd_settings)
    settings_menu.add_item('Yürüyüş Fiziği Ayarları') { DroneFlightRig.open_walk_settings }
    settings_menu.add_item('Odak Noktası Ayarları') { DroneFlightRig.open_focus_settings }
    settings_menu.add_item(cmd_controller)
    settings_menu.add_separator
    settings_menu.add_item('Performans / Kalite…') { DroneFlightRig::Performance.open_dialog }
    settings_menu.add_item('Sistem Raporu') do
      DroneFlightRig::Performance.print_report
      DroneFlightRig::Guard.message(DroneFlightRig::Performance.report.join("\n"))
    end
    settings_menu.add_item('Güvenli Modu Sıfırla') do
      DroneFlightRig::Performance.reset_safe_mode
      Sketchup.status_text = 'OmniFly güvenli mod sıfırlandı.'
    end
    settings_menu.add_item('Yörünge Güvenliği…') { DroneFlightRig::Rev34Safety.configure }
    settings_menu.add_separator
    settings_menu.add_item('Ayarları İçe Aktar (.json)') { SettingsTransfer.import_dialog }
    settings_menu.add_item('Ayarları Dışa Aktar (.json)') { SettingsTransfer.export_dialog }
    settings_menu.add_item('crash.log Dışa Aktar…') { DroneFlightRig::Rev34Safety.export_log }

    file_loaded(__FILE__)
  end
end


# ============================================================================
# REV9 WALK MODE PATCH
# Existing drone/focus engine is intentionally left intact and extended here.
# ============================================================================
module DroneFlightRig
  WALK_BODY_HEIGHT = 1.69.m.to_f unless const_defined?(:WALK_BODY_HEIGHT)
  WALK_EYE_HEIGHT  = 1.60.m.to_f unless const_defined?(:WALK_EYE_HEIGHT)
  WALK_RADIUS      = 0.24.m.to_f unless const_defined?(:WALK_RADIUS)
  WALK_SPEED       = 1.40.m.to_f unless const_defined?(:WALK_SPEED)
  RUN_SPEED        = 3.60.m.to_f unless const_defined?(:RUN_SPEED)
  JUMP_SPEED       = 4.20.m.to_f unless const_defined?(:JUMP_SPEED)
  WALK_GRAVITY     = 9.81.m.to_f unless const_defined?(:WALK_GRAVITY)
  WALK_STEP_HEIGHT = 0.18.m.to_f unless const_defined?(:WALK_STEP_HEIGHT)
  WALK_MAX_SLOPE   = 45.0 unless const_defined?(:WALK_MAX_SLOPE)
  WALK_GROUND_SNAP = 0.12.m.to_f unless const_defined?(:WALK_GROUND_SNAP)
  WALK_PROBE       = 0.35.m.to_f unless const_defined?(:WALK_PROBE)
  WALK_MAX_FALL_SPEED = 55.0.m.to_f unless const_defined?(:WALK_MAX_FALL_SPEED)

  WALK_BOB_V = 0.022.m.to_f unless const_defined?(:WALK_BOB_V)
  WALK_BOB_L = 0.010.m.to_f unless const_defined?(:WALK_BOB_L)
  RUN_BOB_V  = 0.010.m.to_f unless const_defined?(:RUN_BOB_V)
  RUN_BOB_L  = 0.005.m.to_f unless const_defined?(:RUN_BOB_L)
  WALK_BOB_HZ = 1.85 unless const_defined?(:WALK_BOB_HZ)
  RUN_BOB_HZ  = 2.65 unless const_defined?(:RUN_BOB_HZ)

  class FlightController
    alias_method :rev8_drone_physics_step, :physics_step unless method_defined?(:rev8_drone_physics_step)
    alias_method :rev8_original_reset_camera, :reset_camera unless method_defined?(:rev8_original_reset_camera)

    def rev8_walk_init
      return if defined?(@rev8_walk_initialized) && @rev8_walk_initialized
      @rev8_walk_initialized = true
      @mode = :drone
      @walk_feet = nil
      @walk_grounded = false
      @walk_vertical_speed = 0.0
      @walk_bob_phase = 0.0
      @walk_bob_vertical = 0.0
      @walk_bob_lateral = 0.0
      @pending_jump = false
      @last_walk_count = nil
    end

    def reset_camera(view = nil)
      rev8_walk_init
      @mode = :drone
      @walk_feet = nil
      @walk_grounded = false
      @walk_vertical_speed = 0.0
      @walk_bob_phase = 0.0
      @walk_bob_vertical = 0.0
      @walk_bob_lateral = 0.0
      @pending_jump = false
      rev8_original_reset_camera(view)
    end

    def process_commands(data, view)
      rev8_walk_init

      walk = data['walk_count']
      unless walk.nil?
        walk = walk.to_i
        if !@last_walk_count.nil? && walk != @last_walk_count
          toggle_walk_mode
          @last_camera_state = nil
        end
        @last_walk_count = walk
      end

      # A her iki modda da Scene kaydeder.
      a = data['a_count']
      unless a.nil?
        a = a.to_i
        if !@last_a_count.nil? && a != @last_a_count
          DroneFlightRig.add_waypoint_scene
        end
        @last_a_count = a
      end

      # X yalnızca yürüyüş modunda zıplama event'idir.
      x = data['x_count']
      unless x.nil?
        x = x.to_i

        @last_x_count = x if !defined?(@last_x_count) || @last_x_count.nil?

        if x != @last_x_count
          if @mode == :walk
            @jump_buffer_until =
              Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.18
            @pending_jump = true
          end

          @last_x_count = x
        end
      end

      b = data['b_count']
      unless b.nil?
        b = b.to_i
        reset_camera(view) if !@last_b_count.nil? && b != @last_b_count
        @last_b_count = b
      end

      y = data['y_count']
      unless y.nil?
        y = y.to_i
        DroneFlightRig.capture_4k_snapshot(false) if !@last_y_count.nil? && y != @last_y_count
        @last_y_count = y
      end

      focus = data['focus_count']
      unless focus.nil?
        focus = focus.to_i
        if !@last_focus_count.nil? && focus != @last_focus_count
          DroneFlightRig.gamepad_toggle_focus
          force_camera_refresh
        end
        @last_focus_count = focus
      end
    end

    def toggle_walk_mode
      rev8_walk_init
      if @mode == :walk
        @mode = :drone
        @walk_feet = nil
        @walk_grounded = false
        @walk_vertical_speed = 0.0
        @walk_bob_vertical = 0.0
        @walk_bob_lateral = 0.0
        @vel = Geom::Vector3d.new(0.0,0.0,0.0)
        Sketchup.status_text = 'DRONE MODU AKTİF'
        return true
      end

      hit = walk_ground_hit(Geom::Point3d.new(@pos.x, @pos.y, @pos.z + WALK_STEP_HEIGHT + WALK_PROBE))
      unless hit
        Sketchup.status_text = 'YÜRÜYÜŞ: Kameranın altında yürünebilir yüzey bulunamadı.'
        UI.beep
        return false
      end

      @walk_feet = hit[:point]
      @walk_grounded = true
      @walk_vertical_speed = 0.0
      @walk_bob_phase = 0.0
      @walk_bob_vertical = 0.0
      @walk_bob_lateral = 0.0
      @pending_jump = false
      @mode = :walk
      @pos = Geom::Point3d.new(@walk_feet.x, @walk_feet.y, @walk_feet.z + WALK_EYE_HEIGHT)
      Sketchup.status_text = 'YÜRÜYÜŞ AKTİF | X: Zıpla | R2: Koş | D-Pad ↑: Drone'
      true
    end

    def physics_step(data, step_seconds)
      rev8_walk_init
      return rev8_drone_physics_step(data, step_seconds) unless @mode == :walk
      walk_physics_step(data, step_seconds)
    end

    def walk_physics_step(data, dt)
      return false unless @walk_feet

      old_pos = @pos.clone
      old_yaw = @yaw
      old_pitch = @pitch

      lx = data ? apply_deadzone(safe_number(data['lx'])) : 0.0
      ly = data ? apply_deadzone(safe_number(data['ly'])) : 0.0
      rx = data ? apply_deadzone(safe_number(data['rx'])) : 0.0
      ry = data ? apply_deadzone(safe_number(data['ry'])) : 0.0
      yaw_button = data ? apply_deadzone(safe_number(data['yaw'])) : 0.0
      running = data ? !!data['r2_pressed'] : false

      focus_point = FocusLock.point
      if focus_point
        unless @focus_was_active
          @focus_yaw_offset = 0.0
          @focus_pitch_offset = 0.0
          @focus_was_active = true
        end

        eye = Geom::Point3d.new(@walk_feet.x,@walk_feet.y,@walk_feet.z + WALK_EYE_HEIGHT)
        dx = focus_point.x - eye.x
        dy = focus_point.y - eye.y
        dz = focus_point.z - eye.z
        h = Math.sqrt(dx*dx + dy*dy)
        if h > 0.000001
          base_yaw = Math.atan2(-dx,dy) * 180.0 / Math::PI
          base_pitch = Math.atan2(dz,h) * 180.0 / Math::PI
          @focus_yaw_offset += (-rx * @yaw_speed * 0.8) * dt * REFERENCE_FPS
          @focus_pitch_offset += (ry * @pitch_speed) * dt * REFERENCE_FPS
          @focus_pitch_offset = [[@focus_pitch_offset, -85.0-base_pitch].max, 85.0-base_pitch].min
          @yaw = (base_yaw + @focus_yaw_offset) % 360.0
          @pitch = [[base_pitch + @focus_pitch_offset,-85.0].max,85.0].min
        end
      else
        @focus_was_active = false
        @yaw += ((yaw_button*@yaw_speed) - (rx*@yaw_speed*0.8)) * dt * REFERENCE_FPS
        @yaw %= 360.0
        @pitch += (ry*@pitch_speed) * dt * REFERENCE_FPS
        @pitch = [[@pitch,-85.0].max,85.0].min
      end

      mag = Math.sqrt(lx*lx + ly*ly)
      if mag > 1.0
        lx /= mag
        ly /= mag
        mag = 1.0
      end

      yaw_rad = @yaw * Math::PI / 180.0
      sy = Math.sin(yaw_rad)
      cy = Math.cos(yaw_rad)
      mx = (-sy*ly) + (cy*lx)
      my = ( cy*ly) + (sy*lx)
      speed = running ? RUN_SPEED : WALK_SPEED
      dist = speed * mag * dt
      walk_move_horizontal(mx*dist,my*dist)

      if @pending_jump
        if @walk_grounded
          @walk_vertical_speed = JUMP_SPEED
          @walk_grounded = false
        end
        @pending_jump = false
      end

      if @walk_grounded
        walk_snap_ground
      else
        @walk_vertical_speed -= WALK_GRAVITY * dt
        @walk_vertical_speed = -WALK_MAX_FALL_SPEED if @walk_vertical_speed < -WALK_MAX_FALL_SPEED
        walk_move_vertical(@walk_vertical_speed * dt)
      end

      if @walk_grounded && dist > 0.0001
        hz = running ? RUN_BOB_HZ : WALK_BOB_HZ
        @walk_bob_phase += Math::PI*2.0*hz*dt
        va = running ? RUN_BOB_V : WALK_BOB_V
        la = running ? RUN_BOB_L : WALK_BOB_L
        @walk_bob_vertical = Math.sin(@walk_bob_phase*2.0)*va
        @walk_bob_lateral = Math.sin(@walk_bob_phase)*la
      else
        decay = [dt*10.0,1.0].min
        @walk_bob_vertical *= (1.0-decay)
        @walk_bob_lateral *= (1.0-decay)
      end

      right_x = Math.cos(yaw_rad)
      right_y = Math.sin(yaw_rad)
      @pos = Geom::Point3d.new(
        @walk_feet.x + right_x*@walk_bob_lateral,
        @walk_feet.y + right_y*@walk_bob_lateral,
        @walk_feet.z + WALK_EYE_HEIGHT + @walk_bob_vertical
      )

      @pos.distance(old_pos) > CAMERA_EPSILON ||
        angle_difference(@yaw,old_yaw).abs > CAMERA_EPSILON ||
        (@pitch-old_pitch).abs > CAMERA_EPSILON
    end

    def walk_move_horizontal(dx,dy)
      walk_try_axis(dx,0.0) if dx.abs > 0.000001
      walk_try_axis(0.0,dy) if dy.abs > 0.000001
    end

    def walk_try_axis(dx,dy)
      cur = @walk_feet
      candidate = Geom::Point3d.new(cur.x+dx,cur.y+dy,cur.z)
      origin = Geom::Point3d.new(candidate.x,candidate.y,cur.z + WALK_STEP_HEIGHT + WALK_PROBE)
      hit = walk_ground_hit(origin)

      # Ufuk koruması: aşağıda hiçbir yüzey yoksa kenardan çıkma.
      return false unless hit

      dz = hit[:point].z - cur.z
      return false if dz > WALK_STEP_HEIGHT
      return false unless walk_surface_allowed?(hit)
      return false if walk_body_blocked?(cur,dx,dy)

      if dz >= -WALK_GROUND_SNAP
        @walk_feet = Geom::Point3d.new(candidate.x,candidate.y,hit[:point].z)
        @walk_grounded = true
        @walk_vertical_speed = 0.0
      else
        # Ulaşılabilir bir alt yüzey var; gerçek düşüşe izin ver.
        @walk_feet = Geom::Point3d.new(candidate.x,candidate.y,cur.z)
        @walk_grounded = false
      end
      true
    end

    def walk_surface_allowed?(hit)
      path = hit[:path]
      return true unless path.respond_to?(:reverse)
      face = path.reverse.find { |e| e.is_a?(Sketchup::Face) }
      return true unless face

      tr = Geom::Transformation.new
      path.each do |e|
        break if e.equal?(face)
        tr = tr * e.transformation if e.respond_to?(:transformation)
      end
      n = face.normal.transform(tr)
      return true if n.length <= 0.000001
      n.normalize!
      z = [[n.z.abs,0.0].max,1.0].min
      slope = Math.acos(z) * 180.0 / Math::PI
      slope <= WALK_MAX_SLOPE
    rescue StandardError
      true
    end

    def walk_body_blocked?(feet,dx,dy)
      d = Math.sqrt(dx*dx + dy*dy)
      return false if d <= 0.000001
      dir = Geom::Vector3d.new(dx/d,dy/d,0.0)
      reach = d + WALK_RADIUS
      [0.55.m.to_f,1.05.m.to_f,1.48.m.to_f].each do |height|
        origin = Geom::Point3d.new(feet.x,feet.y,feet.z+height)
        hit = walk_ray(origin,dir)
        return true if hit && origin.distance(hit[:point]) <= reach
      end
      false
    end

    def walk_move_vertical(dz)
      return if dz == 0.0
      if dz < 0.0
        origin = Geom::Point3d.new(@walk_feet.x,@walk_feet.y,@walk_feet.z+0.02.m.to_f)
        hit = walk_ground_hit(origin)
        unless hit
          # Sonsuz boşluk: düşüşü durdur ve son güvenli yüksekliği koru.
          @walk_vertical_speed = 0.0
          @walk_grounded = true
          return
        end
        nz = @walk_feet.z + dz
        if nz <= hit[:point].z
          @walk_feet = Geom::Point3d.new(@walk_feet.x,@walk_feet.y,hit[:point].z)
          @walk_vertical_speed = 0.0
          @walk_grounded = true
        else
          @walk_feet.z = nz
        end
      else
        head = Geom::Point3d.new(@walk_feet.x,@walk_feet.y,@walk_feet.z+WALK_BODY_HEIGHT)
        hit = walk_ray(head,Geom::Vector3d.new(0.0,0.0,1.0))
        if hit && head.distance(hit[:point]) <= dz + 0.05.m.to_f
          @walk_vertical_speed = 0.0
        else
          @walk_feet.z += dz
        end
      end
    end

    def walk_snap_ground
      origin = Geom::Point3d.new(@walk_feet.x,@walk_feet.y,@walk_feet.z + WALK_STEP_HEIGHT + WALK_PROBE)
      hit = walk_ground_hit(origin)
      unless hit
        @walk_vertical_speed = 0.0
        @walk_grounded = true
        return
      end
      dz = hit[:point].z - @walk_feet.z
      if dz.abs <= WALK_STEP_HEIGHT + WALK_PROBE
        @walk_feet.z = hit[:point].z
        @walk_vertical_speed = 0.0
        @walk_grounded = true
      elsif dz < 0.0
        @walk_grounded = false
      end
    end

    def walk_ground_hit(origin)
      walk_ray(origin,Geom::Vector3d.new(0.0,0.0,-1.0))
    end

    def walk_ray(origin,direction)
      model = Sketchup.active_model
      return nil unless model
      result = model.raytest([origin,direction],true)
      return nil unless result
      { point: result[0], path: result[1] }
    rescue StandardError
      nil
    end

    def update_status(data,now)
      rev8_walk_init
      return if (now-@last_status_at) < STATUS_INTERVAL
      @last_status_at = now
      focus_text = FocusLock.enabled? ? " | ODAK:#{FocusLock.target_name}" : ''
      if @mode == :walk
        run = data && data['r2_pressed'] ? 'KOŞU' : 'YÜRÜYÜŞ'
        ground = @walk_grounded ? 'ZEMİN' : 'DÜŞÜŞ'
        Sketchup.status_text = "#{run} | #{ground} | Z:#{@pos.z.round(1)}#{focus_text}"
      elsif data
        Sketchup.status_text = "DRONE [#{data['source']}] | Z:#{@pos.z.round(1)} HIZ:#{@speed.round(2)}#{focus_text}"
      else
        Sketchup.status_text = "OMNIFLY | Gamepad / UDP sinyali bekleniyor...#{focus_text}"
      end
    end
  end
end

# ============================================================================
# REV9 WALK FEEL / SETTINGS PATCH
# REV12: reliable moving jump + slightly stronger run gait.
# ============================================================================
module DroneFlightRig
  WALK_SETTINGS_SECTION = 'DroneFlightRigWalk'.freeze unless const_defined?(:WALK_SETTINGS_SECTION)

  module WalkSettings
    KEYS = [
      :walk_speed,
      :run_speed,
      :ground_accel,
      :ground_decel,
      :air_control,
      :jump_speed,
      :gravity,
      :eye_height,
      :body_radius,
      :step_height,
      :max_slope,
      :walk_bob_strength,
      :run_bob_strength,
      :walk_stride_hz,
      :run_stride_hz
    ].freeze

    DEFAULTS = {
      walk_speed: 1.40.m.to_f,
      run_speed: 3.60.m.to_f,
      ground_accel: 7.0.m.to_f,
      ground_decel: 9.0.m.to_f,
      air_control: 0.28,
      jump_speed: 4.20.m.to_f,
      gravity: 9.81.m.to_f,
      eye_height: 1.60.m.to_f,
      body_radius: 0.24.m.to_f,
      step_height: 0.18.m.to_f,
      max_slope: 45.0,
      walk_bob_strength: 1.0,
      run_bob_strength: 0.65,
      walk_stride_hz: 1.80,
      run_stride_hz: 2.65
    }.freeze

    def self.read(key)
      number = Float(
        Sketchup.read_default(WALK_SETTINGS_SECTION, key.to_s, DEFAULTS[key])
      )
      number.finite? ? number : DEFAULTS[key].to_f
    rescue StandardError, SyntaxError
      DEFAULTS[key].to_f
    end

    def self.all
      result = {}
      KEYS.each { |key| result[key] = read(key) }
      validate(result)
    end

    def self.validate(values)
      v = {}
      KEYS.each do |key|
        raw = values[key] || values[key.to_s] || DEFAULTS[key]
        number = raw.respond_to?(:to_f) ? raw.to_f : Float::NAN
        v[key] = number.finite? ? number : DEFAULTS[key].to_f
      end

      v[:walk_speed] = [v[:walk_speed], 0.10.m.to_f].max
      v[:run_speed] = [v[:run_speed], v[:walk_speed]].max
      v[:ground_accel] = [v[:ground_accel], 0.10.m.to_f].max
      v[:ground_decel] = [v[:ground_decel], 0.10.m.to_f].max
      v[:air_control] = [[v[:air_control], 0.0].max, 1.0].min
      v[:jump_speed] = [v[:jump_speed], 0.0].max
      v[:gravity] = [v[:gravity], 0.10.m.to_f].max
      v[:eye_height] = [v[:eye_height], 0.50.m.to_f].max
      v[:body_radius] = [[v[:body_radius], 0.10.m.to_f].max, 0.60.m.to_f].min
      v[:step_height] = [[v[:step_height], 0.0].max, 0.25.m.to_f].min
      v[:max_slope] = [[v[:max_slope], 1.0].max, 89.0].min
      v[:walk_bob_strength] = [[v[:walk_bob_strength], 0.0].max, 2.0].min
      v[:run_bob_strength] = [[v[:run_bob_strength], 0.0].max, 2.0].min
      v[:walk_stride_hz] = [[v[:walk_stride_hz], 0.5].max, 4.0].min
      v[:run_stride_hz] = [[v[:run_stride_hz], 0.5].max, 5.0].min
      v
    end

    def self.apply(values)
      validated = validate(values)
      validated.each do |key, value|
        Sketchup.write_default(WALK_SETTINGS_SECTION, key.to_s, value)
      end
      validated
    end

    def self.open_dialog
      current = all

      prompts = [
        'Yürüme Hızı',
        'Koşma Hızı',
        'Yerde İvmelenme',
        'Yerde Yavaşlama',
        'Hava Kontrolü (0.0 - 1.0)',
        'Zıplama İlk Hızı',
        'Yerçekimi',
        'Göz / Kamera Yüksekliği',
        'Karakter Yarıçapı',
        'Otomatik Basamak Yüksekliği',
        'Maksimum Eğim (derece)',
        'Yürüme Kamera Hareketi (0 - 2)',
        'Koşma Kamera Hareketi (0 - 2)',
        'Yürüme Adım Frekansı',
        'Koşma Adım Frekansı'
      ]

      defaults = [
        current[:walk_speed].to_l,
        current[:run_speed].to_l,
        current[:ground_accel].to_l,
        current[:ground_decel].to_l,
        current[:air_control],
        current[:jump_speed].to_l,
        current[:gravity].to_l,
        current[:eye_height].to_l,
        current[:body_radius].to_l,
        current[:step_height].to_l,
        current[:max_slope],
        current[:walk_bob_strength],
        current[:run_bob_strength],
        current[:walk_stride_hz],
        current[:run_stride_hz]
      ]

      result = UI.inputbox(prompts, defaults, 'OmniFly - Yürüyüş Fiziği')
      return false unless result

      apply(
        walk_speed: result[0],
        run_speed: result[1],
        ground_accel: result[2],
        ground_decel: result[3],
        air_control: result[4],
        jump_speed: result[5],
        gravity: result[6],
        eye_height: result[7],
        body_radius: result[8],
        step_height: result[9],
        max_slope: result[10],
        walk_bob_strength: result[11],
        run_bob_strength: result[12],
        walk_stride_hz: result[13],
        run_stride_hz: result[14]
      )

      DroneFlightRig.reload_walk_settings
      true
    end
  end

  class FlightController
    alias_method :rev9_original_update_camera, :update_camera unless method_defined?(:rev9_original_update_camera)

    def rev9_walk_init
      rev8_walk_init
      return if defined?(@rev9_walk_initialized) && @rev9_walk_initialized

      @rev9_walk_initialized = true
      @walk_vel_x = 0.0
      @walk_vel_y = 0.0
      @walk_camera_pitch_bob = 0.0
      @walk_camera_roll = 0.0
      @walk_step_impact = 0.0
      @jump_buffer_until = 0.0
      @last_grounded_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      reload_walk_settings
    end

    def reload_walk_settings
      s = WalkSettings.all
      @ws_walk_speed = s[:walk_speed]
      @ws_run_speed = s[:run_speed]
      @ws_ground_accel = s[:ground_accel]
      @ws_ground_decel = s[:ground_decel]
      @ws_air_control = s[:air_control]
      @ws_jump_speed = s[:jump_speed]
      @ws_gravity = s[:gravity]
      @ws_eye_height = s[:eye_height]
      @ws_radius = s[:body_radius]
      @ws_step_height = s[:step_height]
      @ws_max_slope = s[:max_slope]
      @ws_walk_bob_strength = s[:walk_bob_strength]
      @ws_run_bob_strength = s[:run_bob_strength]
      @ws_walk_stride_hz = s[:walk_stride_hz]
      @ws_run_stride_hz = s[:run_stride_hz]
      true
    end

    alias_method :rev9_rev8_reset_camera, :reset_camera unless method_defined?(:rev9_rev8_reset_camera)
    def reset_camera(view = nil)
      rev9_walk_init
      @walk_vel_x = 0.0
      @walk_vel_y = 0.0
      @walk_camera_pitch_bob = 0.0
      @walk_camera_roll = 0.0
      @walk_step_impact = 0.0
      @jump_buffer_until = 0.0
      @last_grounded_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      rev9_rev8_reset_camera(view)
    end

    alias_method :rev9_rev8_toggle_walk_mode, :toggle_walk_mode unless method_defined?(:rev9_rev8_toggle_walk_mode)
    def toggle_walk_mode
      rev9_walk_init
      was_walk = (@mode == :walk)
      result = rev9_rev8_toggle_walk_mode

      if result
        @walk_vel_x = 0.0
        @walk_vel_y = 0.0
        @walk_camera_pitch_bob = 0.0
        @walk_camera_roll = 0.0
        @walk_step_impact = 0.0

        if !was_walk && @mode == :walk && @walk_feet
          @pos = Geom::Point3d.new(
            @walk_feet.x,
            @walk_feet.y,
            @walk_feet.z + @ws_eye_height
          )
        end
      end

      result
    end

    def physics_step(data, step_seconds)
      rev9_walk_init
      return rev8_drone_physics_step(data, step_seconds) unless @mode == :walk
      rev9_walk_physics_step(data, step_seconds)
    end

    def rev9_walk_physics_step(data, dt)
      return false unless @walk_feet

      old_pos = @pos.clone
      old_yaw = @yaw
      old_pitch = @pitch
      old_roll = @walk_camera_roll
      old_pitch_bob = @walk_camera_pitch_bob

      lx = data ? apply_deadzone(safe_number(data['lx'])) : 0.0
      ly = data ? apply_deadzone(safe_number(data['ly'])) : 0.0
      rx = data ? apply_deadzone(safe_number(data['rx'])) : 0.0
      ry = data ? apply_deadzone(safe_number(data['ry'])) : 0.0
      yaw_button = data ? apply_deadzone(safe_number(data['yaw'])) : 0.0
      running = data ? !!data['r2_pressed'] : false

      # --------------------------
      # LOOK / FOCUS LOCK
      # --------------------------
      focus_point = FocusLock.point
      if focus_point
        unless @focus_was_active
          @focus_yaw_offset = 0.0
          @focus_pitch_offset = 0.0
          @focus_was_active = true
        end

        eye = Geom::Point3d.new(
          @walk_feet.x,
          @walk_feet.y,
          @walk_feet.z + @ws_eye_height
        )

        dx = focus_point.x - eye.x
        dy = focus_point.y - eye.y
        dz = focus_point.z - eye.z
        horizontal = Math.sqrt(dx * dx + dy * dy)

        if horizontal > 0.000001
          base_yaw = Math.atan2(-dx, dy) * 180.0 / Math::PI
          base_pitch = Math.atan2(dz, horizontal) * 180.0 / Math::PI

          @focus_yaw_offset += (-rx * @yaw_speed * 0.8) * dt * REFERENCE_FPS
          @focus_pitch_offset += (ry * @pitch_speed) * dt * REFERENCE_FPS
          @focus_pitch_offset = [[@focus_pitch_offset, -85.0 - base_pitch].max, 85.0 - base_pitch].min

          @yaw = (base_yaw + @focus_yaw_offset) % 360.0
          @pitch = [[base_pitch + @focus_pitch_offset, -85.0].max, 85.0].min
        end
      else
        @focus_was_active = false
        @yaw += ((yaw_button * @yaw_speed) - (rx * @yaw_speed * 0.8)) * dt * REFERENCE_FPS
        @yaw %= 360.0
        @pitch += (ry * @pitch_speed) * dt * REFERENCE_FPS
        @pitch = [[@pitch, -85.0].max, 85.0].min
      end

      # --------------------------
      # INPUT -> DESIRED VELOCITY
      # --------------------------
      magnitude = Math.sqrt(lx * lx + ly * ly)
      if magnitude > 1.0
        lx /= magnitude
        ly /= magnitude
        magnitude = 1.0
      end

      yaw_rad = @yaw * Math::PI / 180.0
      sy = Math.sin(yaw_rad)
      cy = Math.cos(yaw_rad)

      dir_x = (-sy * ly) + (cy * lx)
      dir_y = ( cy * ly) + (sy * lx)
      target_speed = (running ? @ws_run_speed : @ws_walk_speed) * magnitude
      target_vx = dir_x * target_speed
      target_vy = dir_y * target_speed

      if @walk_grounded
        accel = magnitude > 0.001 ? @ws_ground_accel : @ws_ground_decel
        @walk_vel_x = rev9_approach(@walk_vel_x, target_vx, accel * dt)
        @walk_vel_y = rev9_approach(@walk_vel_y, target_vy, accel * dt)
      else
        # Havada mevcut momentum korunur; analog sadece sınırlı düzeltme yapar.
        air_accel = @ws_ground_accel * @ws_air_control
        @walk_vel_x = rev9_approach(@walk_vel_x, target_vx, air_accel * dt)
        @walk_vel_y = rev9_approach(@walk_vel_y, target_vy, air_accel * dt)
      end

      # Hareket yönünden bağımsız güvenilir zıplama.
      # Grounded bilgisi basamak/kenar sorgularında tek fizik adımı için
      # kaybolabildiğinden 140 ms coyote time + 180 ms input buffer kullanılır.
      now_jump = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @last_grounded_at = now_jump if @walk_grounded

      jump_requested =
        @pending_jump ||
        (defined?(@jump_buffer_until) && now_jump <= @jump_buffer_until)

      can_jump =
        @walk_grounded ||
        (defined?(@last_grounded_at) && (now_jump - @last_grounded_at) <= 0.14)

      if jump_requested && can_jump
        @walk_vertical_speed = @ws_jump_speed
        @walk_grounded = false
        @walk_step_impact = 1.0
        @pending_jump = false
        @jump_buffer_until = 0.0
      elsif defined?(@jump_buffer_until) && now_jump > @jump_buffer_until
        @pending_jump = false
      end

      walk_move_horizontal(@walk_vel_x * dt, @walk_vel_y * dt)

      if @walk_grounded
        walk_snap_ground
      else
        @walk_vertical_speed -= @ws_gravity * dt
        @walk_vertical_speed = -WALK_MAX_FALL_SPEED if @walk_vertical_speed < -WALK_MAX_FALL_SPEED
        walk_move_vertical(@walk_vertical_speed * dt)
      end

      # --------------------------
      # ORGANIC GAIT
      # --------------------------
      horizontal_speed = Math.sqrt(@walk_vel_x * @walk_vel_x + @walk_vel_y * @walk_vel_y)
      speed_ref = running ? @ws_run_speed : @ws_walk_speed
      speed_ratio = speed_ref > 0.000001 ? [[horizontal_speed / speed_ref, 0.0].max, 1.25].min : 0.0

      if @walk_grounded && speed_ratio > 0.03
        stride_hz = running ? @ws_run_stride_hz : @ws_walk_stride_hz
        strength = running ? @ws_run_bob_strength : @ws_walk_bob_strength
        @walk_bob_phase += Math::PI * 2.0 * stride_hz * speed_ratio * dt

        phase = @walk_bob_phase
        # Çift tepe + topuk darbesi: saf sinüs değil, adım hissi.
        vertical_shape = (-0.55 * Math.cos(phase * 2.0)) + (0.16 * Math.cos(phase * 4.0))
        lateral_shape = Math.sin(phase)
        pitch_shape = Math.sin(phase * 2.0 + 0.35)
        roll_shape = -Math.sin(phase)

        # Yürüyüşte belirgin, koşuda daha sık ama daha kontrollü kafa hareketi.
        # Koşu, Rev11'de neredeyse drone stabilitesine inmişti.
        # Rev12'de hareket hissi bir miktar geri getirildi; yine de
        # yürüyüşten belirgin biçimde daha kontrollüdür.
        base_v = running ? 0.014.m.to_f : 0.018.m.to_f
        base_l = running ? 0.007.m.to_f : 0.009.m.to_f
        base_pitch = running ? 0.12 : 0.14
        base_roll = running ? 0.075 : 0.09

        target_bob_v = vertical_shape * base_v * strength * speed_ratio
        target_bob_l = lateral_shape * base_l * strength * speed_ratio
        target_pitch_bob = pitch_shape * base_pitch * strength * speed_ratio
        target_roll = roll_shape * base_roll * strength * speed_ratio

        smooth = [dt * 7.0, 1.0].min
        @walk_bob_vertical += (target_bob_v - @walk_bob_vertical) * smooth
        @walk_bob_lateral += (target_bob_l - @walk_bob_lateral) * smooth
        @walk_camera_pitch_bob += (target_pitch_bob - @walk_camera_pitch_bob) * smooth
        @walk_camera_roll += (target_roll - @walk_camera_roll) * smooth
      else
        smooth = [dt * 6.0, 1.0].min
        @walk_bob_vertical += (0.0 - @walk_bob_vertical) * smooth
        @walk_bob_lateral += (0.0 - @walk_bob_lateral) * smooth
        @walk_camera_pitch_bob += (0.0 - @walk_camera_pitch_bob) * smooth
        @walk_camera_roll += (0.0 - @walk_camera_roll) * smooth
      end

      # Zıplama/inişte hafif atalet. İnişteki ani darbeyi yumuşatır.
      @walk_step_impact *= [1.0 - dt * 4.5, 0.0].max
      landing_offset = -@walk_step_impact * 0.006.m.to_f

      right_x = Math.cos(yaw_rad)
      right_y = Math.sin(yaw_rad)

      @pos = Geom::Point3d.new(
        @walk_feet.x + right_x * @walk_bob_lateral,
        @walk_feet.y + right_y * @walk_bob_lateral,
        @walk_feet.z + @ws_eye_height + @walk_bob_vertical + landing_offset
      )

      @pos.distance(old_pos) > CAMERA_EPSILON ||
        angle_difference(@yaw, old_yaw).abs > CAMERA_EPSILON ||
        (@pitch - old_pitch).abs > CAMERA_EPSILON ||
        (@walk_camera_roll - old_roll).abs > 0.0001 ||
        (@walk_camera_pitch_bob - old_pitch_bob).abs > 0.0001
    end

    def rev9_approach(current, target, max_delta)
      delta = target - current
      return target if delta.abs <= max_delta
      current + (delta < 0.0 ? -max_delta : max_delta)
    end

    # Override the old constant-based collision values with rev9 settings.
    def walk_try_axis(dx, dy)
      rev9_walk_init

      cur = @walk_feet
      candidate = Geom::Point3d.new(
        cur.x + dx,
        cur.y + dy,
        cur.z
      )

      # ------------------------------------------------------
      # HAVADAYKEN YATAY HAREKET
      #
      # Eski hata:
      # Zıplama @walk_grounded=false ve pozitif dikey hız veriyordu,
      # fakat hemen ardından yatay hareket bu metotta zemini tekrar
      # bulup @walk_grounded=true yapıyor ve dikey hızı 0'lıyordu.
      # Sonuç: dururken zıplıyor, yürürken/koşarken zıplamıyordu.
      #
      # Havada yatay çözümleyici artık yalnızca X/Y hareketini ve
      # gövde çarpışmasını çözer; dikey fiziğe ASLA dokunmaz.
      # ------------------------------------------------------
      airborne =
        !@walk_grounded ||
        @walk_vertical_speed > 0.000001

      if airborne
        # Ufuk güvenliği korunur: aday XY konumunun altında hiçbir
        # SketchUp yüzeyi yoksa o yöne ilerlemeye izin verilmez.
        probe_origin = Geom::Point3d.new(
          candidate.x,
          candidate.y,
          cur.z + @ws_step_height + WALK_PROBE
        )

        support_hit = walk_ground_hit(probe_origin)
        return false unless support_hit
        return false unless rev9_surface_allowed?(support_hit)

        # Havada duvar/kolon gibi gerçek engeller yine çarpışma üretir.
        return false if walk_body_blocked?(cur, dx, dy)

        @walk_feet = Geom::Point3d.new(
          candidate.x,
          candidate.y,
          cur.z
        )

        # Özellikle korunuyor:
        # @walk_grounded = false
        # @walk_vertical_speed değiştirilmez.
        return true
      end

      # ------------------------------------------------------
      # YERDEYKEN NORMAL ZEMİN / BASAMAK ÇÖZÜMÜ
      # ------------------------------------------------------
      origin = Geom::Point3d.new(
        candidate.x,
        candidate.y,
        cur.z + @ws_step_height + WALK_PROBE
      )

      hit = walk_ground_hit(origin)
      return false unless hit

      dz = hit[:point].z - cur.z
      return false if dz > @ws_step_height
      return false unless rev9_surface_allowed?(hit)
      return false if walk_body_blocked?(cur, dx, dy)

      if dz >= -WALK_GROUND_SNAP
        @walk_feet = Geom::Point3d.new(
          candidate.x,
          candidate.y,
          hit[:point].z
        )
        @walk_grounded = true
        @walk_vertical_speed = 0.0
      else
        @walk_feet = Geom::Point3d.new(
          candidate.x,
          candidate.y,
          cur.z
        )
        @walk_grounded = false
      end

      true
    end

    def rev9_surface_allowed?(hit)
      path = hit[:path]
      return true unless path.respond_to?(:reverse)
      face = path.reverse.find { |e| e.is_a?(Sketchup::Face) }
      return true unless face

      tr = Geom::Transformation.new
      path.each do |e|
        break if e.equal?(face)
        tr = tr * e.transformation if e.respond_to?(:transformation)
      end

      n = face.normal.transform(tr)
      return true if n.length <= 0.000001
      n.normalize!
      z = [[n.z.abs, 0.0].max, 1.0].min
      slope = Math.acos(z) * 180.0 / Math::PI
      slope <= @ws_max_slope
    rescue StandardError
      true
    end

    def walk_body_blocked?(feet, dx, dy)
      rev9_walk_init
      distance = Math.sqrt(dx * dx + dy * dy)
      return false if distance <= 0.000001

      dir = Geom::Vector3d.new(dx / distance, dy / distance, 0.0)
      reach = distance + @ws_radius

      [0.55.m.to_f, 1.05.m.to_f, 1.48.m.to_f].each do |height|
        origin = Geom::Point3d.new(feet.x, feet.y, feet.z + height)
        hit = walk_ray(origin, dir)
        return true if hit && origin.distance(hit[:point]) <= reach
      end
      false
    end

    def update_camera(view, force, now)
      rev9_walk_init
      return rev9_original_update_camera(view, force, now) unless @mode == :walk
      return unless view

      pitch_with_gait = [[@pitch + @walk_camera_pitch_bob, -85.0].max, 85.0].min
      state = [
        @pos.x, @pos.y, @pos.z,
        @yaw, pitch_with_gait,
        @walk_camera_roll,
        FocusLock.enabled?
      ]

      return if !force && @last_camera_state == state

      yaw_rad = @yaw * Math::PI / 180.0
      pitch_rad = pitch_with_gait * Math::PI / 180.0
      cp = Math.cos(pitch_rad)

      forward = Geom::Vector3d.new(
        -Math.sin(yaw_rad) * cp,
         Math.cos(yaw_rad) * cp,
         Math.sin(pitch_rad)
      )
      forward.normalize! if forward.length > 0.000001

      target = @pos.offset(forward, @look_distance)

      # Small gait roll around view axis.
      up = Geom::Vector3d.new(0.0, 0.0, 1.0)
      if @walk_camera_roll.abs > 0.000001
        roll_rad = @walk_camera_roll * Math::PI / 180.0
        tr = Geom::Transformation.rotation(ORIGIN, forward, roll_rad)
        up = up.transform(tr)
      end

      view.camera.perspective = true
      view.camera.set(@pos, target, up)
      view.invalidate
      @last_camera_state = state
      @last_camera_at = now
    end
  end

  def self.reload_walk_settings
    if @flight_controller && @flight_controller.respond_to?(:reload_walk_settings)
      @flight_controller.reload_walk_settings
    end
  end

  def self.open_walk_settings
    WalkSettings.open_dialog
  end

end


# ============================================================================
# REV16 ROUTE RECORDER / AUTO SCENE GENERATOR + TOOLBAR/MENU/CLEANUP
#
# D-Pad RIGHT:
#   1st press -> starts route recording
#   2nd press -> stops route recording, creates a physical polyline,
#                asks for scene count and places cameras at equal distances.
#
# The recorder works in both DRONE and WALK modes.
# Route geometry is created only after recording stops so live flight
# performance is not damaged by continuous SketchUp entity creation.
# ============================================================================
module DroneFlightRig
  ROUTE_MIN_POINT_DISTANCE = 0.005.m.to_f unless const_defined?(:ROUTE_MIN_POINT_DISTANCE)
  ROUTE_MIN_TOTAL_LENGTH   = 0.02.m.to_f  unless const_defined?(:ROUTE_MIN_TOTAL_LENGTH)
  ROUTE_MAX_SCENES         = 2000         unless const_defined?(:ROUTE_MAX_SCENES)

  # Toolbar / Extensions menüsü için ortak giriş noktası.
  # D-Pad Sağ ile aynı rota kayıt motorunu kullanır.
  def self.toggle_route_recording
    model = Sketchup.active_model
    return unless model

    unless @flight_controller &&
           @flight_controller.running
      UI.messagebox(
        "Rota kaydı için önce Drone FPV kontrolünü başlat.\n\n" \
        "Özellik hem Drone hem Yürüyüş modunda çalışır."
      )
      return
    end

    if @flight_controller.route_recording?
      @flight_controller.finish_route_recording_from_ui(
        model.active_view
      )
    else
      @flight_controller.start_route_recording_from_ui
    end
  end

  # İstenen toplu temizlik:
  # - Modeldeki TÜM Scene/Page kayıtlarını siler.
  # - Yalnızca DroneFlightRigRoute etiketi taşıyan fiziksel rota
  #   gruplarını siler; kullanıcının diğer geometrilerine dokunmaz.
  # - Devam eden rota kaydı varsa önce sessizce iptal eder.
  def self.clear_all_scenes_and_routes
    model = Sketchup.active_model
    return unless model

    route_groups =
      model.entities.grep(Sketchup::Group).select { |group|
        group.valid? &&
          !group.get_attribute(
            'DroneFlightRigRoute',
            'recorded_at'
          ).nil?
      }

    scene_count = model.pages.count
    route_count = route_groups.length

    if scene_count == 0 && route_count == 0
      Sketchup.status_text =
        'Silinecek Scene veya FPV rota bulunamadı.'
      return
    end

    answer =
      UI.messagebox(
        "TÜM SCENE VE ROTALAR SİLİNECEK\n\n" \
        "Scene sayısı: #{scene_count}\n" \
        "FPV rota sayısı: #{route_count}\n\n" \
        "A tuşuyla elle kaydettiğin Scene'ler de dahil olmak üzere " \
        "modeldeki bütün Scene'ler silinecek.\n" \
        "Diğer model geometrilerine dokunulmayacak.\n\n" \
        "Devam edilsin mi?",
        MB_YESNO
      )

    return unless answer == IDYES

    if @flight_controller &&
       @flight_controller.respond_to?(:cancel_route_recording)
      @flight_controller.cancel_route_recording
    end

    # Animasyon sürerken Scene silmek SketchUp'ı çökertebiliyor.
    SmoothRoutePreview.stop if defined?(SmoothRoutePreview)
    page_options = model.options['PageOptions']
    old_transition = page_options['ShowTransition']
    page_options['ShowTransition'] = false

    model.start_operation(
      'Tüm FPV Scene ve Rotaları Sil',
      true
    )

    # Pages koleksiyonunu silerken koleksiyonu doğrudan iterate etmek
    # yerine önce Array'e kopyalıyoruz.
    pages_to_delete =
      model.pages.to_a

    pages_to_delete.each { |page|
      model.pages.erase(page)
    }

    valid_routes =
      route_groups.select(&:valid?)

    model.entities.erase_entities(
      valid_routes
    ) unless valid_routes.empty?

    model.commit_operation
    page_options['ShowTransition'] = old_transition

    Sketchup.status_text =
      "✅ #{scene_count} Scene ve #{route_count} FPV rota silindi."
  rescue StandardError => e
    begin
      model.abort_operation if model
      page_options['ShowTransition'] = old_transition if page_options
    rescue StandardError
    end

    puts "[Drone][Rota Temizle] #{e.class}: #{e.message}"
    puts e.backtrace.join("\n") if e.backtrace

    UI.messagebox(
      "Scene / rota temizliği sırasında hata oluştu:\n\n#{e.message}"
    )
  end

  class FlightController
    alias_method :rev13_route_original_process_commands, :process_commands unless method_defined?(:rev13_route_original_process_commands)
    alias_method :rev13_route_original_physics_step, :physics_step unless method_defined?(:rev13_route_original_physics_step)
    alias_method :rev13_route_original_update_status, :update_status unless method_defined?(:rev13_route_original_update_status)
    alias_method :rev13_route_original_reset_camera, :reset_camera unless method_defined?(:rev13_route_original_reset_camera)

    def rev13_route_init
      @route_recording = false if !defined?(@route_recording)
      @route_samples = [] unless defined?(@route_samples) && @route_samples
      @last_route_count = nil unless defined?(@last_route_count)
      @route_status_at = 0.0 unless defined?(@route_status_at)
      @route_started_at = nil unless defined?(@route_started_at)
      @last_route_group = nil unless defined?(@last_route_group)
    end

    def route_recording?
      rev13_route_init
      @route_recording == true
    end

    def start_route_recording_from_ui
      rev13_start_route_recording
    end

    def finish_route_recording_from_ui(view = nil)
      rev13_finish_route_recording(
        view || Sketchup.active_model.active_view
      )
    end

    def cancel_route_recording
      rev13_route_init

      was_recording = @route_recording

      @route_recording = false
      @route_samples.clear
      @route_started_at = nil

      Sketchup.status_text =
        'Aktif rota kaydı iptal edildi.' if was_recording

      true
    end

    def process_commands(data, view)
      rev13_route_init
      rev13_route_original_process_commands(data, view)

      route = data['route_count']
      return if route.nil?

      route = route.to_i

      if @last_route_count.nil?
        @last_route_count = route
        return
      end

      if route != @last_route_count
        if @route_recording
          rev13_finish_route_recording(view)
        else
          rev13_start_route_recording
        end
      end

      @last_route_count = route
    end

    def physics_step(data, step_seconds)
      rev13_route_init

      changed =
        rev13_route_original_physics_step(
          data,
          step_seconds
        )

      rev13_capture_route_sample if @route_recording

      changed
    end

    def reset_camera(view = nil)
      rev13_route_init

      # Reset, route recording stateini silently corrupt etmesin.
      # Kayıt devam eder; reset sonrası yeni kamera noktası doğal olarak kayda girer.
      rev13_route_original_reset_camera(view)
    end

    def update_status(data, now)
      rev13_route_init
      rev13_route_original_update_status(data, now)

      return unless @route_recording
      return if (now - @route_status_at) < 0.25

      @route_status_at = now

      base = Sketchup.status_text.to_s
      base = 'DRONE' if base.empty?

      Sketchup.status_text =
        "#{base} | 🔴 ROTA KAYDI: #{@route_samples.length} nokta"
    end

    def rev13_start_route_recording
      rev13_route_init

      @route_samples.clear
      @route_recording = true
      @route_started_at =
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

      rev13_capture_route_sample(true)

      Sketchup.status_text =
        '🔴 ROTA KAYDI BAŞLADI | D-Pad Sağ veya Toolbar Rota düğmesi ile bitir.'
    end

    def rev13_finish_route_recording(view = nil)
      rev13_route_init

      return unless @route_recording

      rev13_capture_route_sample(true)
      @route_recording = false

      samples =
        rev13_compact_route_samples(
          @route_samples
        )

      if samples.length < 2
        UI.messagebox(
          "Rota oluşturulamadı.\n\n" \
          "Kayıt sırasında yeterli kamera hareketi bulunamadı."
        )
        @route_samples.clear
        return
      end

      total_length =
        rev13_route_length(
          samples
        )

      if total_length < ROUTE_MIN_TOTAL_LENGTH
        UI.messagebox(
          "Rota çok kısa.\n\n" \
          "Scene dağıtmak için biraz daha uzun bir hareket kaydet."
        )
        @route_samples.clear
        return
      end

      route_group =
        rev13_create_physical_route(
          samples,
          total_length
        )

      @last_route_group = route_group

      default_count =
        [
          [
            (total_length / 1.0.m.to_f).round + 1,
            12
          ].max,
          60
        ].min

      result =
        UI.inputbox(
          ['Oluşturulacak Scene Sayısı'],
          [default_count],
          'Rota Üzerinde Eşit Aralıklı Scene Oluştur'
        )

      if result.nil?
        Sketchup.status_text =
          "Rota kaydedildi. Uzunluk: #{total_length.to_l} | Scene oluşturma iptal edildi."
        @route_samples.clear
        return
      end

      scene_count =
        result[0].to_i

      if scene_count < 2 ||
         scene_count > ROUTE_MAX_SCENES
        UI.messagebox(
          "Scene sayısı 2 ile #{ROUTE_MAX_SCENES} arasında olmalı.\n\n" \
          "İlk ve son rota noktalarının ikisi de Scene olarak oluşturulur."
        )
        @route_samples.clear
        return
      end

      created =
        rev13_create_route_scenes(
          samples,
          scene_count,
          route_group,
          view
        )

      @route_samples.clear

      Sketchup.status_text =
        "✅ Rota tamamlandı | #{created} Scene | Eşit mesafe | Uzunluk: #{total_length.to_l}"
    rescue StandardError => e
      @route_recording = false
      puts "[Drone][Rota] Bitirme hatasi: #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Rota işlenirken hata oluştu:\n\n#{e.message}"
      )
    end

    def rev13_route_eye
      # Walk modunda kamera bob'unu fiziksel rota çizgisine taşımıyoruz.
      # Böylece rota gerçekten yürüyüş güzergâhını gösterir, küçük kafa
      # sallantıları polyline'ı titreştirmez.
      if @mode == :walk &&
         defined?(@walk_feet) &&
         @walk_feet
        eye_height =
          if defined?(@ws_eye_height) && @ws_eye_height
            @ws_eye_height
          else
            WALK_EYE_HEIGHT
          end

        return Geom::Point3d.new(
          @walk_feet.x,
          @walk_feet.y,
          @walk_feet.z + eye_height
        )
      end

      @pos.clone
    end

    def rev13_capture_route_sample(force = false)
      return unless @route_recording

      eye =
        rev13_route_eye

      focus =
        FocusLock.point

      sample = {
        point: eye.clone,
        yaw: @yaw.to_f,
        pitch: @pitch.to_f,
        focus:
          focus ?
            focus.clone :
            nil,
        mode: @mode
      }

      if !force && !@route_samples.empty?
        previous =
          @route_samples[-1]

        distance =
          previous[:point].distance(
            sample[:point]
          )

        yaw_delta =
          angle_difference(
            sample[:yaw],
            previous[:yaw]
          ).abs

        pitch_delta =
          (sample[:pitch] - previous[:pitch]).abs

        focus_changed =
          (!!previous[:focus]) !=
          (!!sample[:focus])

        # Aynı fizik konumunu gereksiz yere onlarca kez saklamıyoruz.
        # Ancak kullanıcı yerinde dönerse bakış yönünün değişimi korunur.
        return if
          distance < ROUTE_MIN_POINT_DISTANCE &&
          yaw_delta < 0.35 &&
          pitch_delta < 0.35 &&
          !focus_changed
      end

      @route_samples << sample
    end

    def rev13_compact_route_samples(samples)
      result = []

      samples.each do |sample|
        if result.empty?
          result << sample
          next
        end

        last =
          result[-1]

        distance =
          last[:point].distance(
            sample[:point]
          )

        if distance <= 0.000001
          # Aynı konumda dönülmüşse son bakış bilgisini koru.
          result[-1] = sample
        else
          result << sample
        end
      end

      result
    end

    def rev13_route_length(samples)
      length = 0.0

      samples.each_cons(2) do |a, b|
        length +=
          a[:point].distance(
            b[:point]
          )
      end

      length
    end

    def rev13_create_physical_route(samples, total_length)
      model =
        Sketchup.active_model

      timestamp =
        Time.now.strftime(
          '%Y%m%d_%H%M%S'
        )

      model.start_operation(
        'FPV Rota Çizgisi Oluştur',
        true
      )

      group =
        model.entities.add_group

      group.name =
        "FPV_Rota_#{timestamp}"

      route_entities =
        group.entities

      samples.each_cons(2) do |a, b|
        p1 = a[:point]
        p2 = b[:point]

        next if
          p1.distance(p2) <=
          0.000001

        route_entities.add_line(
          p1,
          p2
        )
      end

      group.set_attribute(
        'DroneFlightRigRoute',
        'recorded_at',
        timestamp
      )

      group.set_attribute(
        'DroneFlightRigRoute',
        'length_inches',
        total_length.to_f
      )

      group.set_attribute(
        'DroneFlightRigRoute',
        'sample_count',
        samples.length
      )

      model.commit_operation

      group
    rescue StandardError
      model.abort_operation if model
      raise
    end

    def rev13_build_cumulative(samples)
      cumulative =
        [0.0]

      samples.each_cons(2) do |a, b|
        cumulative <<
          (
            cumulative[-1] +
            a[:point].distance(
              b[:point]
            )
          )
      end

      cumulative
    end

    def rev13_lerp(a, b, t)
      a + ((b - a) * t)
    end

    def rev13_lerp_angle(a, b, t)
      delta =
        angle_difference(
          b,
          a
        )

      (a + delta * t) % 360.0
    end

    def rev13_lerp_point(a, b, t)
      Geom::Point3d.new(
        rev13_lerp(a.x, b.x, t),
        rev13_lerp(a.y, b.y, t),
        rev13_lerp(a.z, b.z, t)
      )
    end

    def rev13_interpolated_sample(samples, cumulative, target_distance)
      return samples.first if target_distance <= 0.0

      total =
        cumulative[-1]

      return samples.last if target_distance >= total

      right =
        cumulative.bsearch_index {
          |distance|
          distance >= target_distance
        }

      right = 1 if right.nil? || right < 1
      left = right - 1

      segment_start =
        cumulative[left]

      segment_end =
        cumulative[right]

      segment_length =
        segment_end -
        segment_start

      t =
        if segment_length <= 0.000001
          0.0
        else
          (target_distance - segment_start) /
          segment_length
        end

      a =
        samples[left]

      b =
        samples[right]

      # Focus bilgisi yalnızca segmentin iki ucunda da aktifse
      # interpolate edilir. Böylece focus aç/kapat sınırında odak
      # yanlışlıkla komşu odaksız bölüme taşmaz.
      focus =
        if a[:focus] && b[:focus]
          rev13_lerp_point(
            a[:focus],
            b[:focus],
            t
          )
        else
          nil
        end

      {
        point:
          rev13_lerp_point(
            a[:point],
            b[:point],
            t
          ),
        yaw:
          rev13_lerp_angle(
            a[:yaw],
            b[:yaw],
            t
          ),
        pitch:
          rev13_lerp(
            a[:pitch],
            b[:pitch],
            t
          ),
        focus: focus
      }
    end

    def rev13_scene_camera_target(sample)
      eye =
        sample[:point]

      focus =
        sample[:focus]

      if focus &&
         eye.distance(focus) >
           0.000001
        return focus
      end

      yaw_rad =
        sample[:yaw] *
        Math::PI /
        180.0

      pitch_rad =
        sample[:pitch] *
        Math::PI /
        180.0

      cp =
        Math.cos(
          pitch_rad
        )

      direction =
        Geom::Vector3d.new(
          -Math.sin(yaw_rad) * cp,
           Math.cos(yaw_rad) * cp,
           Math.sin(pitch_rad)
        )

      direction.normalize! if
        direction.length >
        0.000001

      eye.offset(
        direction,
        @look_distance
      )
    end

    def rev13_create_route_scenes(samples, count, route_group, view)
      model =
        Sketchup.active_model

      pages =
        model.pages

      cumulative =
        rev13_build_cumulative(
          samples
        )

      total =
        cumulative[-1]

      timestamp =
        Time.now.strftime(
          '%H%M%S'
        )

      source_camera =
        view ?
          view.camera :
          model.active_view.camera

      source_fov =
        (source_camera.perspective? ? source_camera.fov : 35.0)

      source_aspect =
        source_camera.aspect_ratio

      model.start_operation(
        'FPV Rota Scene Oluştur',
        true
      )

      created = 0

      count.times do |index|
        distance =
          if count <= 1
            0.0
          else
            total *
            index.to_f /
            (count - 1).to_f
          end

        sample =
          rev13_interpolated_sample(
            samples,
            cumulative,
            distance
          )

        eye =
          sample[:point]

        target =
          rev13_scene_camera_target(
            sample
          )

        name =
          format(
            'FPV_Rota_%s_%03d',
            timestamp,
            index + 1
          )

        page =
          pages.add(
            name,
            PAGE_USE_CAMERA
          )

        page.use_camera =
          true

        camera =
          page.camera

        camera.perspective =
          true

        camera.set(
          eye,
          target,
          Geom::Vector3d.new(
            0.0,
            0.0,
            1.0
          )
        )

        camera.fov =
          source_fov

        camera.aspect_ratio =
          source_aspect

        # Rota çizgisi düzenleme sırasında görünür kalır, ancak
        # otomatik oluşturulan Scene'lerde görünmez. Böylece edit/video
        # çıktısında kılavuz çizgisi kadraja girmez.
        if route_group &&
           route_group.valid? &&
           page.respond_to?(:set_drawingelement_visibility)
          begin
            # Group görünürlüğünün Scene'e gerçekten kaydedilmesi için
            # hidden objects özelliğini de etkinleştir.
            page.use_hidden_objects = true if
              page.respond_to?(:use_hidden_objects=)

            page.set_drawingelement_visibility(
              route_group,
              false
            )
          rescue StandardError
            # Eski SketchUp sürümlerinde destek yoksa Scene üretimini
            # durdurma; rota normal görünürlüğüyle kalır.
          end
        end

        created += 1
      end

      model.commit_operation

      created
    rescue StandardError
      model.abort_operation if model
      raise
    end
  end
end


# ============================================================================
# REV16 AUTO CINEMATIC
#
# Tek Toolbar düğmesi:
#   - Şablon + kalite seçilir.
#   - Odak şablonları aktif odak hedefini veya seçili Group/Component'i kullanır.
#   - Serbest rota şablonları model sınırlarına göre otomatik ölçeklenir.
#   - Önce gerçek fiziksel rota çizgisi oluşturulur.
#   - Kullanıcı onaylarsa rota üzerinde eşit mesafeli Scene'ler otomatik üretilir.
#   - Scene sayısı, hız, geçiş ve duraksama kalitesine göre otomatik hesaplanır.
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    FOCUS_TEMPLATES = [
      'Odak - 360 Orbit',
      'Odak - Yarım Orbit',
      'Odak - Spiral Yükseliş',
      'Odak - Hero Reveal',
      'Odak - Yaklaş + Orbit'
    ].freeze

    ROUTE_TEMPLATES = [
      'Rota - Düz Flyby',
      'Rota - S-Curve Flyby',
      'Rota - Yükselen Geçiş',
      'Rota - Mimari Çevre Turu'
    ].freeze

    TEMPLATES =
      (FOCUS_TEMPLATES + ROUTE_TEMPLATES).freeze

    QUALITIES = [
      'Hızlı',
      'Sinematik',
      'Ultra Sinematik'
    ].freeze

    QUALITY = {
      'Hızlı' => {
        spacing_m: 2.20,
        min_scenes: 16,
        max_scenes: 45,
        speed_mps: 4.50,
        edge_slow: 0.35,
        endpoint_pause: 0.60,
        key_pause: 0.15
      },
      'Sinematik' => {
        spacing_m: 1.10,
        min_scenes: 28,
        max_scenes: 80,
        speed_mps: 2.80,
        edge_slow: 0.60,
        endpoint_pause: 1.20,
        key_pause: 0.35
      },
      'Ultra Sinematik' => {
        spacing_m: 0.65,
        min_scenes: 48,
        max_scenes: 140,
        speed_mps: 2.20,
        edge_slow: 0.85,
        endpoint_pause: 1.80,
        key_pause: 0.55
      }
    }.freeze

    TEMPLATE_DENSITY = {
      'Odak - 360 Orbit' => 1.15,
      'Odak - Yarım Orbit' => 1.10,
      'Odak - Spiral Yükseliş' => 1.25,
      'Odak - Hero Reveal' => 1.15,
      'Odak - Yaklaş + Orbit' => 1.25,
      'Rota - Düz Flyby' => 0.80,
      'Rota - S-Curve Flyby' => 1.15,
      'Rota - Yükselen Geçiş' => 0.95,
      'Rota - Mimari Çevre Turu' => 1.20
    }.freeze

    module_function

    def open
      model = Sketchup.active_model
      return unless model

      controller =
        DroneFlightRig.instance_variable_get(
          :@flight_controller
        )

      # Auto Cinematic yalnızca çalışan DRONE modunda kullanılabilir.
      unless controller &&
             controller.running
        UI.messagebox(
          "Auto Cinematic yalnızca Drone FPV aktifken çalışır.\n\n" \
          "Önce Drone FPV kontrolünü başlat, sonra tekrar Auto Cinematic'e bas."
        )
        return
      end

      unless controller.mode == :drone
        UI.messagebox(
          "Auto Cinematic yalnızca DRONE moduna özeldir.\n\n" \
          "Yürüyüş modundan Drone moduna geç ve tekrar dene."
        )
        return
      end

      # Kullanıcı özellikle önce bir odak seçmiş ve kilidi aktif etmiş olmalı.
      # Auto Cinematic artık kendi kendine seçimden odak atamaz.
      unless FocusLock.enabled? &&
             FocusLock.target &&
             FocusLock.point
        UI.messagebox(
          "Auto Cinematic için önce aktif bir Odak Kilidi gerekli.\n\n" \
          "1. Bir Group veya Component seç.\n" \
          "2. Odak Kilidi ata ve aç.\n" \
          "3. Drone modu aktifken Auto Cinematic'i çalıştır."
        )
        return
      end

      result =
        UI.inputbox(
          [
            'Sinematik Şablon',
            'Kalite'
          ],
          [
            'Odak - 360 Orbit',
            'Sinematik'
          ],
          [
            TEMPLATES.join('|'),
            QUALITIES.join('|')
          ],
          '🎬 Auto Cinematic'
        )

      return if result.nil?

      template = result[0].to_s
      quality_name = result[1].to_s

      unless TEMPLATES.include?(template)
        UI.messagebox('Geçerli bir sinematik şablon seçilmedi.')
        return
      end

      quality =
        QUALITY[quality_name] ||
        QUALITY['Sinematik']

      context =
        build_context(
          template
        )

      return unless context

      samples =
        generate_samples(
          template,
          context
        )

      if samples.nil? || samples.length < 2
        UI.messagebox(
          "Şablon rotası oluşturulamadı."
        )
        return
      end

      total =
        controller.rev13_route_length(
          samples
        )

      if total <= 0.000001
        UI.messagebox('Oluşturulan rota çok kısa.')
        return
      end

      scene_count =
        automatic_scene_count(
          template,
          total,
          quality
        )

      duration =
        estimated_duration(
          total,
          scene_count,
          quality
        )

      route_group =
        controller.rev13_create_physical_route(
          samples,
          total
        )

      route_group.name =
        "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'auto_cinematic',
        true
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'template',
        template
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'quality',
        quality_name
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'planned_scene_count',
        scene_count
      )

      answer =
        UI.messagebox(
          "AUTO CINEMATIC ÖNİZLEME HAZIR\n\n" \
          "Şablon: #{template}\n" \
          "Kalite: #{quality_name}\n" \
          "Rota uzunluğu: #{total.to_l}\n" \
          "Otomatik Scene: #{scene_count}\n" \
          "Tahmini süre: #{format('%.1f', duration)} sn\n\n" \
          "Fiziksel rota çizgisi modelde oluşturuldu.\n" \
          "Bu rota üzerinde Scene'ler oluşturulsun mu?",
          MB_YESNO
        )

      unless answer == IDYES
        Sketchup.status_text =
          'Auto Cinematic rota önizlemesi bırakıldı; Scene oluşturulmadı.'
        return
      end

      created =
        create_scenes(
          controller,
          samples,
          scene_count,
          route_group,
          template,
          quality_name,
          quality
        )

      Sketchup.status_text =
        "🎬 Auto Cinematic hazır | #{template} | #{created} Scene"

      UI.messagebox(
        "AUTO CINEMATIC TAMAMLANDI\n\n" \
        "#{created} Scene eşit rota aralıklarıyla oluşturuldu.\n" \
        "Hız, geçiş ve duraksamalar '#{quality_name}' profiline göre ayarlandı."
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Auto Cinematic sırasında hata oluştu:\n\n#{e.message}"
      )
    end

    def focus_template?(template)
      template.start_with?('Odak -')
    end

    def build_context(template)
      model =
        Sketchup.active_model

      if focus_template?(template)
        # Ön koşul open() içinde doğrulandı; burada sadece mevcut aktif
        # odak hedefini kullanıyoruz.
        target =
          FocusLock.target

        bounds =
          transformed_entity_bounds(
            target
          )

        focus_point =
          FocusLock.point

        {
          bounds: bounds,
          center: focus_point,
          focus: focus_point,
          target: target,
          camera: model.active_view.camera
        }
      else
        # Serbest rota şablonları da artık seçilmiş odak nesnesinin
        # ölçeğini temel alır. Böylece tüm Auto Cinematic sistemi
        # kullanıcı tarafından belirlenen yapıya göre ölçeklenir.
        target =
          FocusLock.target

        bounds =
          transformed_entity_bounds(
            target
          )

        {
          bounds: bounds,
          center: FocusLock.point,
          focus: FocusLock.point,
          target: target,
          camera: model.active_view.camera
        }
      end
    end

    def transformed_entity_bounds(entity)
      local =
        entity.definition.bounds

      t =
        entity.transformation

      min = local.min
      max = local.max

      corners = [
        [min.x, min.y, min.z],
        [max.x, min.y, min.z],
        [min.x, max.y, min.z],
        [max.x, max.y, min.z],
        [min.x, min.y, max.z],
        [max.x, min.y, max.z],
        [min.x, max.y, max.z],
        [max.x, max.y, max.z]
      ]

      bb =
        Geom::BoundingBox.new

      corners.each do |xyz|
        bb.add(
          Geom::Point3d.new(
            xyz[0],
            xyz[1],
            xyz[2]
          ).transform(t)
        )
      end

      bb
    end

    def clean_model_bounds(model)
      bb =
        Geom::BoundingBox.new

      model.entities.each do |entity|
        next unless entity.respond_to?(:bounds)
        next unless entity.valid?

        if entity.is_a?(Sketchup::Group) &&
           !entity.get_attribute(
             'DroneFlightRigRoute',
             'recorded_at'
           ).nil?
          next
        end

        begin
          ebb = entity.bounds
          bb.add(ebb.min)
          bb.add(ebb.max)
        rescue StandardError
        end
      end

      bb
    end

    def dimensions(context)
      bb =
        context[:bounds]

      width =
        [bb.width.to_f, 0.50.m.to_f].max

      depth =
        [bb.height.to_f, 0.50.m.to_f].max

      height =
        [bb.depth.to_f, 0.50.m.to_f].max

      horizontal =
        Math.sqrt(
          width * width +
          depth * depth
        )

      {
        width: width,
        depth: depth,
        height: height,
        horizontal: horizontal
      }
    end

    def current_angle_around(center, camera)
      eye =
        camera.eye

      Math.atan2(
        eye.y - center.y,
        eye.x - center.x
      )
    end

    def point_on_orbit(center, radius, angle, z)
      Geom::Point3d.new(
        center.x +
          Math.cos(angle) * radius,
        center.y +
          Math.sin(angle) * radius,
        z
      )
    end

    def generate_samples(template, context)
      dims =
        dimensions(
          context
        )

      case template
      when 'Odak - 360 Orbit'
        focus_360(context, dims)
      when 'Odak - Yarım Orbit'
        focus_half(context, dims)
      when 'Odak - Spiral Yükseliş'
        focus_spiral(context, dims)
      when 'Odak - Hero Reveal'
        focus_hero(context, dims)
      when 'Odak - Yaklaş + Orbit'
        focus_approach_orbit(context, dims)
      when 'Rota - Düz Flyby'
        route_straight(context, dims)
      when 'Rota - S-Curve Flyby'
        route_s_curve(context, dims)
      when 'Rota - Yükselen Geçiş'
        route_rising(context, dims)
      when 'Rota - Mimari Çevre Turu'
        route_perimeter(context, dims)
      else
        nil
      end
    end

    def focus_360(context, dims)
      center =
        context[:center]

      radius =
        [
          dims[:horizontal] * 0.95,
          dims[:height] * 1.20,
          2.0.m.to_f
        ].max

      z =
        center.z +
        dims[:height] * 0.12

      start =
        current_angle_around(
          center,
          context[:camera]
        )

      samples = []

      181.times do |i|
        t = i / 180.0

        p =
          point_on_orbit(
            center,
            radius,
            start + Math::PI * 2.0 * t,
            z
          )

        samples <<
          focus_sample(
            p,
            center
          )
      end

      samples
    end

    def focus_half(context, dims)
      center =
        context[:center]

      radius =
        [
          dims[:horizontal] * 0.90,
          dims[:height] * 1.15,
          2.0.m.to_f
        ].max

      base =
        current_angle_around(
          center,
          context[:camera]
        )

      z =
        center.z +
        dims[:height] * 0.10

      samples = []

      121.times do |i|
        t = i / 120.0
        angle =
          base +
          (-105.0 + 210.0 * t) *
          Math::PI /
          180.0

        samples <<
          focus_sample(
            point_on_orbit(
              center,
              radius,
              angle,
              z
            ),
            center
          )
      end

      samples
    end

    def focus_spiral(context, dims)
      center =
        context[:center]

      radius0 =
        [
          dims[:horizontal] * 1.00,
          dims[:height] * 1.20,
          2.5.m.to_f
        ].max

      base =
        current_angle_around(
          center,
          context[:camera]
        )

      samples = []

      201.times do |i|
        t = i / 200.0

        radius =
          radius0 *
          (1.0 - 0.15 * t)

        z =
          center.z -
          dims[:height] * 0.20 +
          dims[:height] * 1.10 * t

        angle =
          base +
          Math::PI * 2.40 * t

        samples <<
          focus_sample(
            point_on_orbit(
              center,
              radius,
              angle,
              z
            ),
            center
          )
      end

      samples
    end

    def focus_hero(context, dims)
      center =
        context[:center]

      base =
        current_angle_around(
          center,
          context[:camera]
        )

      near_r =
        [
          dims[:horizontal] * 0.85,
          dims[:height] * 1.10,
          2.0.m.to_f
        ].max

      far_r =
        near_r * 1.85

      samples = []

      141.times do |i|
        t = i / 140.0

        eased =
          0.5 -
          0.5 * Math.cos(
            Math::PI * t
          )

        radius =
          far_r +
          (near_r - far_r) *
          eased

        angle =
          base +
          (-28.0 + 70.0 * eased) *
          Math::PI /
          180.0

        z =
          center.z -
          dims[:height] * 0.18 +
          dims[:height] * 0.42 *
          eased

        samples <<
          focus_sample(
            point_on_orbit(
              center,
              radius,
              angle,
              z
            ),
            center
          )
      end

      samples
    end

    def focus_approach_orbit(context, dims)
      center =
        context[:center]

      base =
        current_angle_around(
          center,
          context[:camera]
        )

      orbit_r =
        [
          dims[:horizontal] * 0.90,
          dims[:height] * 1.10,
          2.0.m.to_f
        ].max

      far_r =
        orbit_r * 2.0

      z =
        center.z +
        dims[:height] * 0.08

      samples = []

      181.times do |i|
        t = i / 180.0

        if t < 0.28
          u =
            t / 0.28

          radius =
            far_r +
            (orbit_r - far_r) *
            (
              0.5 -
              0.5 * Math.cos(
                Math::PI * u
              )
            )

          angle =
            base -
            35.0 *
            Math::PI /
            180.0
        else
          u =
            (t - 0.28) /
            0.72

          radius =
            orbit_r

          angle =
            base -
            35.0 *
            Math::PI /
            180.0 +
            235.0 *
            Math::PI /
            180.0 *
            u
        end

        samples <<
          focus_sample(
            point_on_orbit(
              center,
              radius,
              angle,
              z
            ),
            center
          )
      end

      samples
    end

    def route_basis(context, dims)
      center =
        context[:center]

      camera =
        context[:camera]

      eye =
        camera.eye

      dx =
        center.x - eye.x

      dy =
        center.y - eye.y

      len =
        Math.sqrt(dx * dx + dy * dy)

      if len < 0.000001
        fx = 0.0
        fy = 1.0
      else
        fx = dx / len
        fy = dy / len
      end

      rx = fy
      ry = -fx

      {
        fx: fx,
        fy: fy,
        rx: rx,
        ry: ry
      }
    end

    def offset_point(center, basis, forward, right, z_offset)
      Geom::Point3d.new(
        center.x +
          basis[:fx] * forward +
          basis[:rx] * right,
        center.y +
          basis[:fy] * forward +
          basis[:ry] * right,
        center.z + z_offset
      )
    end

    def route_straight(context, dims)
      center =
        context[:center]

      basis =
        route_basis(
          context,
          dims
        )

      half =
        dims[:horizontal] * 1.35

      side =
        [dims[:width], dims[:depth]].max *
        0.80

      z =
        dims[:height] * 0.28

      samples = []

      101.times do |i|
        t = i / 100.0

        p =
          offset_point(
            center,
            basis,
            -half + 2.0 * half * t,
            side,
            z
          )

        look =
          Geom::Point3d.new(
            center.x +
              basis[:fx] *
              half *
              (t - 0.35),
            center.y +
              basis[:fy] *
              half *
              (t - 0.35),
            center.z +
              dims[:height] * 0.08
          )

        samples <<
          look_sample(
            p,
            look
          )
      end

      samples
    end

    def route_s_curve(context, dims)
      center =
        context[:center]

      basis =
        route_basis(
          context,
          dims
        )

      half =
        dims[:horizontal] * 1.45

      amplitude =
        [dims[:width], dims[:depth]].max *
        0.90

      z =
        dims[:height] * 0.32

      samples = []

      151.times do |i|
        t = i / 150.0

        forward =
          -half +
          2.0 * half * t

        right =
          Math.sin(
            (t * 2.0 - 1.0) *
            Math::PI
          ) *
          amplitude

        p =
          offset_point(
            center,
            basis,
            forward,
            right,
            z
          )

        look =
          Geom::Point3d.new(
            center.x +
              basis[:fx] *
              forward *
              0.25,
            center.y +
              basis[:fy] *
              forward *
              0.25,
            center.z +
              dims[:height] * 0.08
          )

        samples <<
          look_sample(
            p,
            look
          )
      end

      samples
    end

    def route_rising(context, dims)
      center =
        context[:center]

      basis =
        route_basis(
          context,
          dims
        )

      half =
        dims[:horizontal] * 1.40

      side =
        [dims[:width], dims[:depth]].max *
        0.55

      samples = []

      121.times do |i|
        t = i / 120.0

        forward =
          -half +
          2.0 * half * t

        right =
          side *
          (1.0 - 0.35 * t)

        z =
          -dims[:height] * 0.30 +
          dims[:height] * 1.05 * t

        p =
          offset_point(
            center,
            basis,
            forward,
            right,
            z
          )

        look =
          Geom::Point3d.new(
            center.x +
              basis[:fx] *
              forward *
              0.18,
            center.y +
              basis[:fy] *
              forward *
              0.18,
            center.z +
              dims[:height] * 0.12
          )

        samples <<
          look_sample(
            p,
            look
          )
      end

      samples
    end

    def route_perimeter(context, dims)
      center =
        context[:center]

      hx =
        [dims[:width] * 0.95, 2.0.m.to_f].max

      hy =
        [dims[:depth] * 0.95, 2.0.m.to_f].max

      z =
        center.z +
        dims[:height] * 0.18

      corners = [
        Geom::Point3d.new(center.x - hx, center.y - hy, z),
        Geom::Point3d.new(center.x + hx, center.y - hy, z),
        Geom::Point3d.new(center.x + hx, center.y + hy, z),
        Geom::Point3d.new(center.x - hx, center.y + hy, z),
        Geom::Point3d.new(center.x - hx, center.y - hy, z)
      ]

      samples = []

      corners.each_cons(2) do |a, b|
        31.times do |i|
          next if !samples.empty? && i == 0

          t = i / 30.0

          # Smoothstep ile köşeye giriş/çıkış biraz yumuşatılır.
          s =
            t * t *
            (3.0 - 2.0 * t)

          p =
            Geom::Point3d.new(
              a.x + (b.x - a.x) * s,
              a.y + (b.y - a.y) * s,
              a.z + (b.z - a.z) * s
            )

          samples <<
            look_sample(
              p,
              Geom::Point3d.new(
                center.x,
                center.y,
                center.z +
                  dims[:height] * 0.08
              )
            )
        end
      end

      samples
    end

    def focus_sample(point, focus)
      {
        point: point,
        yaw: 0.0,
        pitch: 0.0,
        focus: focus.clone,
        mode: :auto
      }
    end

    def look_sample(point, look_at)
      vector =
        look_at - point

      length =
        vector.length

      if length <= 0.000001
        yaw = 0.0
        pitch = 0.0
      else
        yaw =
          Math.atan2(
            -vector.x,
            vector.y
          ) *
          180.0 /
          Math::PI

        ratio =
          vector.z /
          length

        ratio =
          [
            1.0,
            [
              -1.0,
              ratio
            ].max
          ].min

        pitch =
          Math.asin(
            ratio
          ) *
          180.0 /
          Math::PI
      end

      {
        point: point,
        yaw: yaw,
        pitch: pitch,
        focus: nil,
        mode: :auto
      }
    end

    def automatic_scene_count(template, total_inches, quality)
      total_m =
        total_inches /
        1.0.m.to_f

      density =
        TEMPLATE_DENSITY[template] ||
        1.0

      desired =
        (
          total_m /
          quality[:spacing_m] *
          density
        ).round + 1

      [
        quality[:max_scenes],
        [
          quality[:min_scenes],
          desired
        ].max
      ].min
    end

    def estimated_duration(total_inches, scene_count, quality)
      total_m =
        total_inches /
        1.0.m.to_f

      travel =
        total_m /
        quality[:speed_mps]

      pauses =
        quality[:endpoint_pause] * 2.0 +
        quality[:key_pause] * 2.0

      travel + pauses
    end

    def create_scenes(controller, samples, count, route_group, template, quality_name, quality)
      model =
        Sketchup.active_model

      pages =
        model.pages

      cumulative =
        controller.rev13_build_cumulative(
          samples
        )

      total =
        cumulative[-1]

      view =
        model.active_view

      source_camera =
        view.camera

      source_fov =
        (source_camera.perspective? ? source_camera.fov : 35.0)

      source_aspect =
        source_camera.aspect_ratio

      stamp =
        Time.now.strftime(
          '%H%M%S'
        )

      safe_name =
        safe_template_name(
          template
        )

      segment_distance_m =
        if count > 1
          (
            total /
            (count - 1).to_f
          ) /
          1.0.m.to_f
        else
          0.0
        end

      base_transition =
        if quality[:speed_mps] > 0.0
          segment_distance_m /
          quality[:speed_mps]
        else
          0.5
        end

      # Çok kısa Scene geçişleri SketchUp'ta mekanik görünür.
      base_transition =
        [
          base_transition,
          0.08
        ].max

      model.start_operation(
        'Auto Cinematic Scene Oluştur',
        true
      )

      created = 0

      count.times do |index|
        normalized =
          count <= 1 ?
            0.0 :
            index.to_f /
            (count - 1).to_f

        distance =
          total *
          normalized

        sample =
          controller.rev13_interpolated_sample(
            samples,
            cumulative,
            distance
          )

        eye =
          sample[:point]

        target =
          controller.rev13_scene_camera_target(
            sample
          )

        page =
          pages.add(
            format(
              'AUTO_%s_%s_%03d',
              safe_name,
              stamp,
              index + 1
            ),
            PAGE_USE_CAMERA
          )

        page.use_camera =
          true

        camera =
          page.camera

        camera.perspective =
          true

        camera.set(
          eye,
          target,
          Geom::Vector3d.new(
            0.0,
            0.0,
            1.0
          )
        )

        camera.fov =
          source_fov

        camera.aspect_ratio =
          source_aspect

        # Başlangıç ve finalde yavaşlama:
        # edge_weight uçlarda 1, ortada 0 olur.
        edge_weight =
          (
            Math.cos(
              Math::PI *
              normalized
            ).abs
          ) ** 3

        transition =
          base_transition *
          (
            1.0 +
            quality[:edge_slow] *
            edge_weight
          )

        if page.respond_to?(:transition_time=)
          begin
            page.transition_time =
              transition
          rescue StandardError
          end
        end

        delay =
          0.0

        if index == 0 ||
           index == count - 1
          delay =
            quality[:endpoint_pause]
        elsif key_scene?(
                template,
                normalized
              )
          delay =
            quality[:key_pause]
        end

        if page.respond_to?(:delay_time=)
          begin
            page.delay_time =
              delay
          rescue StandardError
          end
        end

        if route_group &&
           route_group.valid? &&
           page.respond_to?(:set_drawingelement_visibility)
          begin
            page.use_hidden_objects = true if
              page.respond_to?(:use_hidden_objects=)

            page.set_drawingelement_visibility(
              route_group,
              false
            )
          rescue StandardError
          end
        end

        if page.respond_to?(:set_attribute)
          page.set_attribute(
            'DroneFlightRigAutoCinematic',
            'template',
            template
          )

          page.set_attribute(
            'DroneFlightRigAutoCinematic',
            'quality',
            quality_name
          )

          page.set_attribute(
            'DroneFlightRigAutoCinematic',
            'normalized_position',
            normalized
          )
        end

        created += 1
      end

      model.commit_operation
      created
    rescue StandardError
      model.abort_operation if model
      raise
    end

    def key_scene?(template, normalized)
      marks =
        case template
        when 'Odak - 360 Orbit'
          [0.25, 0.50, 0.75]
        when 'Odak - Yarım Orbit'
          [0.50]
        when 'Odak - Spiral Yükseliş'
          [0.50]
        when 'Odak - Hero Reveal'
          [0.72]
        when 'Odak - Yaklaş + Orbit'
          [0.28, 0.72]
        when 'Rota - Düz Flyby'
          [0.50]
        when 'Rota - S-Curve Flyby'
          [0.33, 0.66]
        when 'Rota - Yükselen Geçiş'
          [0.50]
        when 'Rota - Mimari Çevre Turu'
          [0.25, 0.50, 0.75]
        else
          []
        end

      marks.any? { |mark|
        (normalized - mark).abs <
          0.012
      }
    end

    def safe_template_name(template)
      template
        .gsub('Odak - ', '')
        .gsub('Rota - ', '')
        .tr(
          'çğıöşüÇĞİÖŞÜ ',
          'cgiosuCGIOSU_'
        )
        .gsub(
          /[^A-Za-z0-9_+\-]/,
          ''
        )
    end
  end

  def self.open_auto_cinematic
    AutoCinematic.open
  end
end

# ============================================================================
# REV21 AUTO CINEMATIC EXPANSION
# - Faster Fast profile + Social Media profile
# - Framing modes: Full Building / Balanced / Close-Dramatic
# - Additional social-media and interior-design routes
# - FOV + target bounds based automatic framing for orbit shots
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    remove_const(:FOCUS_TEMPLATES) if const_defined?(:FOCUS_TEMPLATES, false)
    remove_const(:ROUTE_TEMPLATES) if const_defined?(:ROUTE_TEMPLATES, false)
    remove_const(:TEMPLATES) if const_defined?(:TEMPLATES, false)
    remove_const(:QUALITIES) if const_defined?(:QUALITIES, false)
    remove_const(:QUALITY) if const_defined?(:QUALITY, false)
    remove_const(:TEMPLATE_DENSITY) if const_defined?(:TEMPLATE_DENSITY, false)

    FOCUS_TEMPLATES = [
      'Odak - 360 Orbit',
      'Odak - Yarım Orbit',
      'Odak - Spiral Yükseliş',
      'Odak - Hero Reveal',
      'Odak - Yaklaş + Orbit',
      'Sosyal - Fast Orbit Reveal',
      'Sosyal - Hero Sweep',
      'Sosyal - Vertical Reel Rise',
      'Sosyal - Corner Flyby',
      'Mimari - Cephe Hero Arc',
      'Mimari - Detay Push'
    ].freeze

    ROUTE_TEMPLATES = [
      'Rota - Düz Flyby',
      'Rota - S-Curve Flyby',
      'Rota - Yükselen Geçiş',
      'Rota - Mimari Çevre Turu',
      'İç Mekan - Giriş Push',
      'İç Mekan - Oda Reveal',
      'İç Mekan - Çapraz Tanıtım'
    ].freeze

    TEMPLATES = (FOCUS_TEMPLATES + ROUTE_TEMPLATES).freeze

    QUALITIES = [
      'Sosyal Medya',
      'Hızlı',
      'Sinematik',
      'Ultra Sinematik'
    ].freeze

    FRAMINGS = [
      'Tam Yapı',
      'Dengeli',
      'Yakın / Dramatik'
    ].freeze

    QUALITY = {
      # Short-form / Reels / Shorts. Fast, sparse, almost no dead time.
      'Sosyal Medya' => {
        spacing_m: 4.20,
        min_scenes: 9,
        max_scenes: 28,
        speed_mps: 11.0,
        edge_slow: 0.08,
        endpoint_pause: 0.05,
        key_pause: 0.02
      },
      # Rev16 Fast was still too slow. Rev21 roughly doubles travel speed
      # and significantly reduces scene density and pauses.
      'Hızlı' => {
        spacing_m: 3.60,
        min_scenes: 11,
        max_scenes: 32,
        speed_mps: 8.5,
        edge_slow: 0.16,
        endpoint_pause: 0.15,
        key_pause: 0.05
      },
      'Sinematik' => {
        spacing_m: 1.65,
        min_scenes: 22,
        max_scenes: 62,
        speed_mps: 4.4,
        edge_slow: 0.42,
        endpoint_pause: 0.65,
        key_pause: 0.18
      },
      'Ultra Sinematik' => {
        spacing_m: 0.90,
        min_scenes: 38,
        max_scenes: 105,
        speed_mps: 3.2,
        edge_slow: 0.65,
        endpoint_pause: 1.00,
        key_pause: 0.32
      }
    }.freeze

    TEMPLATE_DENSITY = {
      'Odak - 360 Orbit' => 1.00,
      'Odak - Yarım Orbit' => 0.95,
      'Odak - Spiral Yükseliş' => 1.05,
      'Odak - Hero Reveal' => 0.95,
      'Odak - Yaklaş + Orbit' => 1.00,
      'Sosyal - Fast Orbit Reveal' => 0.72,
      'Sosyal - Hero Sweep' => 0.68,
      'Sosyal - Vertical Reel Rise' => 0.62,
      'Sosyal - Corner Flyby' => 0.65,
      'Mimari - Cephe Hero Arc' => 0.90,
      'Mimari - Detay Push' => 0.70,
      'Rota - Düz Flyby' => 0.68,
      'Rota - S-Curve Flyby' => 0.90,
      'Rota - Yükselen Geçiş' => 0.78,
      'Rota - Mimari Çevre Turu' => 0.95,
      'İç Mekan - Giriş Push' => 0.62,
      'İç Mekan - Oda Reveal' => 0.74,
      'İç Mekan - Çapraz Tanıtım' => 0.78
    }.freeze

    module_function

    # Strict execution order requested by the user:
    # 1) FPV active, 2) Drone mode, 3) active focus lock,
    # 4) then template / quality / framing selection.
    def open
      model = Sketchup.active_model
      return unless model

      controller = DroneFlightRig.instance_variable_get(:@flight_controller)

      unless controller && controller.running
        UI.messagebox(
          "Auto Cinematic yalnızca Drone FPV aktifken çalışır.\n\n" \
          "Önce Drone FPV kontrolünü başlat, sonra Auto Cinematic'i aç."
        )
        return
      end

      unless controller.mode == :drone
        UI.messagebox(
          "Auto Cinematic yalnızca DRONE moduna özeldir.\n\n" \
          "Yürüyüş modundan Drone moduna geç ve tekrar dene."
        )
        return
      end

      unless FocusLock.enabled? && FocusLock.target && FocusLock.point
        UI.messagebox(
          "Auto Cinematic için önce aktif bir Odak Kilidi gerekli.\n\n" \
          "1. Bir Group veya Component seç.\n" \
          "2. Odak Kilidi ata ve aç.\n" \
          "3. Drone modu aktifken Auto Cinematic'i çalıştır."
        )
        return
      end

      result = UI.inputbox(
        ['Sinematik Şablon', 'Kalite / Hız', 'Kadraj'],
        ['Odak - 360 Orbit', 'Sinematik', 'Dengeli'],
        [TEMPLATES.join('|'), QUALITIES.join('|'), FRAMINGS.join('|')],
        '🎬 Auto Cinematic'
      )
      return if result.nil?

      template = result[0].to_s.strip
      quality_name = result[1].to_s.strip
      framing_name = result[2].to_s.strip

      unless TEMPLATES.include?(template)
        UI.messagebox("Geçerli bir sinematik şablon seçilmedi:\n#{template}")
        return
      end

      quality = QUALITY[quality_name] || QUALITY['Sinematik']
      framing_name = 'Dengeli' unless FRAMINGS.include?(framing_name)

      context = build_context(template)
      return unless context
      context[:framing] = framing_name

      samples = generate_samples(template, context)
      if samples.nil? || samples.length < 2
        UI.messagebox('Şablon rotası oluşturulamadı.')
        return
      end

      total = controller.rev13_route_length(samples)
      if total <= 0.000001
        UI.messagebox('Oluşturulan rota çok kısa.')
        return
      end

      scene_count = automatic_scene_count(template, total, quality)
      duration = estimated_duration(total, scene_count, quality)

      route_group = controller.rev13_create_physical_route(samples, total)
      route_group.name = "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"
      route_group.set_attribute('DroneFlightRigRoute', 'auto_cinematic', true)
      route_group.set_attribute('DroneFlightRigRoute', 'template', template)
      route_group.set_attribute('DroneFlightRigRoute', 'quality', quality_name)
      route_group.set_attribute('DroneFlightRigRoute', 'framing', framing_name)
      route_group.set_attribute('DroneFlightRigRoute', 'planned_scene_count', scene_count)

      answer = UI.messagebox(
        "AUTO CINEMATIC ÖNİZLEME HAZIR\n\n" \
        "Şablon: #{template}\n" \
        "Kalite: #{quality_name}\n" \
        "Kadraj: #{framing_name}\n" \
        "Rota uzunluğu: #{total.to_l}\n" \
        "Otomatik Scene: #{scene_count}\n" \
        "Tahmini süre: #{format('%.1f', duration)} sn\n\n" \
        "Fiziksel rota çizgisi modelde oluşturuldu.\n" \
        "Bu rota üzerinde Scene'ler oluşturulsun mu?",
        MB_YESNO
      )

      unless answer == IDYES
        Sketchup.status_text = 'Auto Cinematic rota önizlemesi bırakıldı; Scene oluşturulmadı.'
        return
      end

      created = create_scenes(
        controller, samples, scene_count, route_group,
        template, quality_name, quality
      )

      Sketchup.status_text = "🎬 Auto Cinematic hazır | #{template} | #{created} Scene"
      UI.messagebox(
        "AUTO CINEMATIC TAMAMLANDI\n\n" \
        "#{created} Scene oluşturuldu.\n" \
        "Profil: #{quality_name}\n" \
        "Kadraj: #{framing_name}"
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic REV21] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace
      UI.messagebox("Auto Cinematic sırasında hata oluştu:\n\n#{e.message}")
    end

    # Real visual center of the selected target. FocusLock.point can be
    # intentionally offset by the user, but full-building framing should not
    # accidentally crop the target merely because the artistic focus shifted.
    def bounds_center(context)
      context[:bounds].center
    end

    def framing_target(context)
      box_center = bounds_center(context)
      user_focus = context[:focus] || context[:center] || box_center

      case context[:framing]
      when 'Tam Yapı'
        box_center
      when 'Yakın / Dramatik'
        user_focus
      else
        # Balanced: preserve artistic focus offsets but keep the optical target
        # mostly near the actual geometry center.
        Geom::Point3d.new(
          box_center.x * 0.68 + user_focus.x * 0.32,
          box_center.y * 0.68 + user_focus.y * 0.32,
          box_center.z * 0.68 + user_focus.z * 0.32
        )
      end
    end

    def target_sphere_radius(context)
      bb = context[:bounds]
      dx = bb.width.to_f * 0.5
      dy = bb.height.to_f * 0.5
      dz = bb.depth.to_f * 0.5
      [Math.sqrt(dx * dx + dy * dy + dz * dz), 0.25.m.to_f].max
    end

    def framing_fill(context)
      case context[:framing]
      when 'Tam Yapı' then 0.68
      when 'Yakın / Dramatik' then 1.08
      else 0.84
      end
    end

    # Conservative all-angle distance. A bounding sphere means an orbit can
    # rotate around the object without one facade unexpectedly leaving frame.
    def auto_frame_distance(context, extra = 1.0)
      camera = context[:camera]
      fov = camera.fov.to_f
      fov = 35.0 if fov <= 1.0 || fov >= 170.0

      half = fov * 0.5 * Math::PI / 180.0
      effective_half = half * framing_fill(context)
      effective_half = [effective_half, 7.0 * Math::PI / 180.0].max

      radius = target_sphere_radius(context)
      distance = radius / Math.sin(effective_half)
      distance * extra
    end

    def orbit_radius(context, dims, artistic_scale = 1.0)
      geometric = [
        dims[:horizontal] * 0.72,
        dims[:height] * 0.95,
        1.5.m.to_f
      ].max * artistic_scale

      # Full/Balanced use fit distance as a floor. Dramatic may intentionally
      # come closer and crop some geometry.
      if context[:framing] == 'Yakın / Dramatik'
        [geometric * 0.82, auto_frame_distance(context, 0.72)].max
      else
        [geometric, auto_frame_distance(context, artistic_scale)].max
      end
    end

    def generate_samples(template, context)
      dims = dimensions(context)

      case template
      when 'Odak - 360 Orbit' then focus_360(context, dims)
      when 'Odak - Yarım Orbit' then focus_half(context, dims)
      when 'Odak - Spiral Yükseliş' then focus_spiral(context, dims)
      when 'Odak - Hero Reveal' then focus_hero(context, dims)
      when 'Odak - Yaklaş + Orbit' then focus_approach_orbit(context, dims)
      when 'Sosyal - Fast Orbit Reveal' then social_fast_orbit_reveal(context, dims)
      when 'Sosyal - Hero Sweep' then social_hero_sweep(context, dims)
      when 'Sosyal - Vertical Reel Rise' then social_vertical_rise(context, dims)
      when 'Sosyal - Corner Flyby' then social_corner_flyby(context, dims)
      when 'Mimari - Cephe Hero Arc' then architecture_facade_arc(context, dims)
      when 'Mimari - Detay Push' then architecture_detail_push(context, dims)
      when 'Rota - Düz Flyby' then route_straight(context, dims)
      when 'Rota - S-Curve Flyby' then route_s_curve(context, dims)
      when 'Rota - Yükselen Geçiş' then route_rising(context, dims)
      when 'Rota - Mimari Çevre Turu' then route_perimeter(context, dims)
      when 'İç Mekan - Giriş Push' then interior_entrance_push(context, dims)
      when 'İç Mekan - Oda Reveal' then interior_room_reveal(context, dims)
      when 'İç Mekan - Çapraz Tanıtım' then interior_diagonal(context, dims)
      else nil
      end
    end

    def focus_360(context, dims)
      center = framing_target(context)
      radius = orbit_radius(context, dims, 1.03)
      z = center.z + dims[:height] * 0.08
      start = current_angle_around(center, context[:camera])
      samples = []

      181.times do |i|
        t = i / 180.0
        p = point_on_orbit(center, radius, start + Math::PI * 2.0 * t, z)
        samples << focus_sample(p, center)
      end
      samples
    end

    def focus_half(context, dims)
      center = framing_target(context)
      radius = orbit_radius(context, dims, 1.00)
      base = current_angle_around(center, context[:camera])
      z = center.z + dims[:height] * 0.06
      samples = []
      121.times do |i|
        t = i / 120.0
        angle = base + (-105.0 + 210.0 * t) * Math::PI / 180.0
        samples << focus_sample(point_on_orbit(center, radius, angle, z), center)
      end
      samples
    end

    def focus_spiral(context, dims)
      center = framing_target(context)
      radius0 = orbit_radius(context, dims, 1.08)
      base = current_angle_around(center, context[:camera])
      samples = []
      201.times do |i|
        t = i / 200.0
        radius = radius0 * (1.0 - 0.12 * t)
        z = center.z - dims[:height] * 0.22 + dims[:height] * 0.95 * t
        angle = base + Math::PI * 2.25 * t
        samples << focus_sample(point_on_orbit(center, radius, angle, z), center)
      end
      samples
    end

    def focus_hero(context, dims)
      center = framing_target(context)
      base = current_angle_around(center, context[:camera])
      near_r = orbit_radius(context, dims, 0.92)
      far_r = near_r * 1.65
      samples = []
      141.times do |i|
        t = i / 140.0
        eased = 0.5 - 0.5 * Math.cos(Math::PI * t)
        radius = far_r + (near_r - far_r) * eased
        angle = base + (-30.0 + 72.0 * eased) * Math::PI / 180.0
        z = center.z - dims[:height] * 0.15 + dims[:height] * 0.35 * eased
        samples << focus_sample(point_on_orbit(center, radius, angle, z), center)
      end
      samples
    end

    def focus_approach_orbit(context, dims)
      center = framing_target(context)
      base = current_angle_around(center, context[:camera])
      orbit_r = orbit_radius(context, dims, 0.98)
      far_r = orbit_r * 1.75
      z = center.z + dims[:height] * 0.05
      samples = []
      181.times do |i|
        t = i / 180.0
        if t < 0.30
          u = t / 0.30
          ease = 0.5 - 0.5 * Math.cos(Math::PI * u)
          radius = far_r + (orbit_r - far_r) * ease
          angle = base - 32.0 * Math::PI / 180.0
        else
          u = (t - 0.30) / 0.70
          radius = orbit_r
          angle = base - 32.0 * Math::PI / 180.0 + 225.0 * Math::PI / 180.0 * u
        end
        samples << focus_sample(point_on_orbit(center, radius, angle, z), center)
      end
      samples
    end

    # ----------------------- SOCIAL MEDIA ROUTES -----------------------
    def social_fast_orbit_reveal(context, dims)
      center = framing_target(context)
      r = orbit_radius(context, dims, 0.90)
      base = current_angle_around(center, context[:camera])
      samples = []
      101.times do |i|
        t = i / 100.0
        # Starts slightly hidden/side-on, then whips through ~150 degrees.
        angle = base - 65.0 * Math::PI / 180.0 + 155.0 * Math::PI / 180.0 * (t * t * (3.0 - 2.0 * t))
        radius = r * (1.20 - 0.20 * t)
        z = center.z - dims[:height] * 0.08 + dims[:height] * 0.20 * t
        samples << focus_sample(point_on_orbit(center, radius, angle, z), center)
      end
      samples
    end

    def social_hero_sweep(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      r = orbit_radius(context, dims, 0.88)
      samples = []
      101.times do |i|
        t = i / 100.0
        s = 0.5 - 0.5 * Math.cos(Math::PI * t)
        forward = -r * 0.85 + r * 1.55 * s
        right = r * (0.85 - 1.55 * s)
        z = dims[:height] * (-0.18 + 0.42 * s)
        p = offset_point(center, basis, forward, right, z)
        samples << focus_sample(p, center)
      end
      samples
    end

    def social_vertical_rise(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      distance = orbit_radius(context, dims, 0.84)
      samples = []
      91.times do |i|
        t = i / 90.0
        s = t * t * (3.0 - 2.0 * t)
        p = offset_point(
          center, basis,
          -distance * 0.25,
          distance * 0.72,
          -dims[:height] * 0.48 + dims[:height] * 1.18 * s
        )
        samples << focus_sample(p, center)
      end
      samples
    end

    def social_corner_flyby(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      d = orbit_radius(context, dims, 0.80)
      samples = []
      101.times do |i|
        t = i / 100.0
        forward = -d * 1.15 + d * 2.1 * t
        right = d * (0.95 - 1.65 * t)
        z = dims[:height] * (0.02 + 0.18 * Math.sin(Math::PI * t))
        p = offset_point(center, basis, forward, right, z)
        samples << focus_sample(p, center)
      end
      samples
    end

    # ----------------------- ARCHITECTURAL ROUTES ----------------------
    def architecture_facade_arc(context, dims)
      center = framing_target(context)
      r = orbit_radius(context, dims, 1.00)
      base = current_angle_around(center, context[:camera])
      samples = []
      131.times do |i|
        t = i / 130.0
        angle = base + (-52.0 + 104.0 * t) * Math::PI / 180.0
        z = center.z + dims[:height] * (0.02 + 0.12 * Math.sin(Math::PI * t))
        samples << focus_sample(point_on_orbit(center, r, angle, z), center)
      end
      samples
    end

    def architecture_detail_push(context, dims)
      center = context[:focus] || framing_target(context)
      basis = route_basis(context, dims)
      far = orbit_radius(context, dims, 1.35)
      near = [auto_frame_distance(context, 0.62), dims[:horizontal] * 0.42].max
      samples = []
      101.times do |i|
        t = i / 100.0
        s = 0.5 - 0.5 * Math.cos(Math::PI * t)
        distance = far + (near - far) * s
        p = offset_point(center, basis, -distance, distance * 0.16 * (1.0 - s), dims[:height] * 0.08)
        samples << focus_sample(p, center)
      end
      samples
    end

    # ----------------------- INTERIOR ROUTES ---------------------------
    # These are intentionally geometry-scaled camera paths, not automatic
    # navigation/pathfinding. They work best when the selected focus target is
    # the room/interior group and there is free camera space along the route.
    def interior_entrance_push(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      depth = [dims[:horizontal] * 0.82, 1.5.m.to_f].max
      side = [dims[:width], dims[:depth]].min * 0.12
      eye_z = [dims[:height] * 0.05, 0.20.m.to_f].max
      samples = []
      91.times do |i|
        t = i / 90.0
        s = t * t * (3.0 - 2.0 * t)
        p = offset_point(center, basis, -depth + depth * 1.10 * s, side * (1.0 - s), eye_z)
        look = offset_point(center, basis, depth * 0.28, -side * 0.4, eye_z * 0.7)
        samples << look_sample(p, look)
      end
      samples
    end

    def interior_room_reveal(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      span = [dims[:width], dims[:depth]].min * 0.46
      depth = dims[:horizontal] * 0.38
      eye_z = [dims[:height] * 0.04, 0.18.m.to_f].max
      samples = []
      111.times do |i|
        t = i / 110.0
        s = 0.5 - 0.5 * Math.cos(Math::PI * t)
        p = offset_point(
          center, basis,
          -depth + depth * 0.72 * s,
          span - span * 1.75 * s,
          eye_z + dims[:height] * 0.05 * Math.sin(Math::PI * t)
        )
        look = offset_point(center, basis, depth * 0.22, 0.0, eye_z * 0.6)
        samples << look_sample(p, look)
      end
      samples
    end

    def interior_diagonal(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)
      forward_span = dims[:horizontal] * 0.50
      side_span = [dims[:width], dims[:depth]].min * 0.38
      eye_z = [dims[:height] * 0.05, 0.18.m.to_f].max
      samples = []
      101.times do |i|
        t = i / 100.0
        p = offset_point(
          center, basis,
          -forward_span + forward_span * 1.65 * t,
          side_span - side_span * 1.70 * t,
          eye_z
        )
        look = offset_point(center, basis, forward_span * 0.22, 0.0, eye_z * 0.55)
        samples << look_sample(p, look)
      end
      samples
    end

    def key_scene?(template, normalized)
      marks = case template
      when 'Odak - 360 Orbit' then [0.25, 0.50, 0.75]
      when 'Odak - Yarım Orbit' then [0.50]
      when 'Odak - Spiral Yükseliş' then [0.50]
      when 'Odak - Hero Reveal' then [0.72]
      when 'Odak - Yaklaş + Orbit' then [0.30, 0.72]
      when 'Sosyal - Fast Orbit Reveal' then [0.72]
      when 'Sosyal - Hero Sweep' then [0.78]
      when 'Sosyal - Vertical Reel Rise' then [0.82]
      when 'Sosyal - Corner Flyby' then [0.56]
      when 'Mimari - Cephe Hero Arc' then [0.50]
      when 'Mimari - Detay Push' then [0.86]
      when 'Rota - Düz Flyby' then [0.50]
      when 'Rota - S-Curve Flyby' then [0.33, 0.66]
      when 'Rota - Yükselen Geçiş' then [0.50]
      when 'Rota - Mimari Çevre Turu' then [0.25, 0.50, 0.75]
      when 'İç Mekan - Giriş Push' then [0.76]
      when 'İç Mekan - Oda Reveal' then [0.62]
      when 'İç Mekan - Çapraz Tanıtım' then [0.50]
      else []
      end
      marks.any? { |mark| (normalized - mark).abs < 0.018 }
    end
  end
end


# ============================================================================
# REV21 AUTO CINEMATIC VISUAL GALLERY
# - Replaces the plain UI.inputbox template selector with UI::HtmlDialog.
# - Every cinematic route is shown as a visual SVG card with description.
# - Quality and framing remain selectable in the same dialog.
# - Existing Rev21 route generation / framing / scene engine is preserved.
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    GALLERY_CARDS = [
      {
        name: 'Odak - 360 Orbit',
        category: 'ODAK',
        desc: 'Yapının çevresinde tam 360° dengeli tur.',
        preview: 'orbit360'
      },
      {
        name: 'Odak - Yarım Orbit',
        category: 'ODAK',
        desc: 'Cepheden yan cepheye güçlü yarım daire geçişi.',
        preview: 'half_orbit'
      },
      {
        name: 'Odak - Spiral Yükseliş',
        category: 'ODAK',
        desc: 'Hedefin çevresinde dönerken yukarı doğru yükselir.',
        preview: 'spiral'
      },
      {
        name: 'Odak - Hero Reveal',
        category: 'ODAK',
        desc: 'Uzak girişten dramatik yaklaşma ve reveal.',
        preview: 'hero_reveal'
      },
      {
        name: 'Odak - Yaklaş + Orbit',
        category: 'ODAK',
        desc: 'Önce hedefe yaklaşır, sonra orbit hareketine bağlanır.',
        preview: 'approach_orbit'
      },
      {
        name: 'Sosyal - Fast Orbit Reveal',
        category: 'SOSYAL',
        desc: 'Reels/Shorts için hızlı reveal ve kısa orbit.',
        preview: 'fast_orbit'
      },
      {
        name: 'Sosyal - Hero Sweep',
        category: 'SOSYAL',
        desc: 'Çapraz ve akıcı bir hero geçişi; kısa videolara uygun.',
        preview: 'hero_sweep'
      },
      {
        name: 'Sosyal - Vertical Reel Rise',
        category: 'SOSYAL',
        desc: 'Dikey videolar için alttan üste yükselen güçlü hareket.',
        preview: 'vertical_rise'
      },
      {
        name: 'Sosyal - Corner Flyby',
        category: 'SOSYAL',
        desc: 'Yapı köşesinden hızlı ve yakın sinematik geçiş.',
        preview: 'corner_flyby'
      },
      {
        name: 'Mimari - Cephe Hero Arc',
        category: 'MİMARİ',
        desc: 'Ana cepheyi vurgulayan kontrollü yay hareketi.',
        preview: 'facade_arc'
      },
      {
        name: 'Mimari - Detay Push',
        category: 'MİMARİ',
        desc: 'Seçili mimari detaya kontrollü yaklaşma.',
        preview: 'detail_push'
      },
      {
        name: 'Rota - Düz Flyby',
        category: 'ROTA',
        desc: 'Modelin yanından doğrusal, temiz ve hızlı geçiş.',
        preview: 'straight'
      },
      {
        name: 'Rota - S-Curve Flyby',
        category: 'ROTA',
        desc: 'Model boyunca yumuşak S eğrisi yapan dinamik geçiş.',
        preview: 's_curve'
      },
      {
        name: 'Rota - Yükselen Geçiş',
        category: 'ROTA',
        desc: 'İlerlerken yüksekliği artıran mimari tanıtım rotası.',
        preview: 'rising'
      },
      {
        name: 'Rota - Mimari Çevre Turu',
        category: 'ROTA',
        desc: 'Yapının çevresini köşelerden dolaşan geniş tanıtım.',
        preview: 'perimeter'
      },
      {
        name: 'İç Mekan - Giriş Push',
        category: 'İÇ MEKAN',
        desc: 'Girişten merkeze doğru sakin bir proje tanıtımı.',
        preview: 'interior_push'
      },
      {
        name: 'İç Mekan - Oda Reveal',
        category: 'İÇ MEKAN',
        desc: 'Odayı köşeden açarak mekânın tamamını ortaya çıkarır.',
        preview: 'room_reveal'
      },
      {
        name: 'İç Mekan - Çapraz Tanıtım',
        category: 'İÇ MEKAN',
        desc: 'Bir köşeden karşı köşeye çapraz iç mekân geçişi.',
        preview: 'interior_diagonal'
      }
    ].freeze unless const_defined?(:GALLERY_CARDS, false)

    module_function

    def gallery_precheck
      model = Sketchup.active_model
      return nil unless model

      controller = DroneFlightRig.instance_variable_get(:@flight_controller)

      unless controller && controller.running
        UI.messagebox(
          "Auto Cinematic yalnızca Drone FPV aktifken çalışır.\n\n" \
          "Önce Drone FPV kontrolünü başlat, sonra Auto Cinematic'i aç."
        )
        return nil
      end

      unless controller.mode == :drone
        UI.messagebox(
          "Auto Cinematic yalnızca DRONE moduna özeldir.\n\n" \
          "Yürüyüş modundan Drone moduna geç ve tekrar dene."
        )
        return nil
      end

      unless FocusLock.enabled? && FocusLock.target && FocusLock.point
        UI.messagebox(
          "Auto Cinematic için önce aktif bir Odak Kilidi gerekli.\n\n" \
          "1. Bir Group veya Component seç.\n" \
          "2. Odak Kilidi ata ve aç.\n" \
          "3. Drone modu aktifken Auto Cinematic'i çalıştır."
        )
        return nil
      end

      controller
    end

    def gallery_svg(kind)
      common = %q{
        <rect x="30" y="26" width="100" height="68" rx="9"
              fill="#232a35" stroke="#697586" stroke-width="2"/>
        <circle cx="80" cy="60" r="5" fill="#f5b642"/>
      }

      paths = {
        'orbit360' => %q{
          <ellipse cx="80" cy="60" rx="66" ry="42" fill="none"
                   stroke="#55b7ff" stroke-width="5" stroke-dasharray="7 5"/>
          <path d="M142 38 l10 2 -6 8" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'half_orbit' => %q{
          <path d="M15 78 C22 10 138 10 145 78"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <circle cx="15" cy="78" r="5" fill="#65d17a"/>
          <circle cx="145" cy="78" r="5" fill="#ff6961"/>
        },
        'spiral' => %q{
          <path d="M18 91 C15 23 145 20 140 72 C137 112 46 106 42 65 C39 38 104 34 112 55"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M112 55 l-2 -12 10 7" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'hero_reveal' => %q{
          <path d="M9 93 C33 94 42 89 58 74 C76 57 102 47 149 38"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <circle cx="9" cy="93" r="5" fill="#65d17a"/>
          <path d="M149 38 l-10 -5 2 11" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'approach_orbit' => %q{
          <path d="M8 90 C35 90 55 75 59 62
                   C64 30 137 28 146 61 C153 89 119 105 91 99"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
        },
        'fast_orbit' => %q{
          <path d="M9 91 C35 89 46 75 55 60
                   C70 29 132 30 146 59 C155 80 130 96 104 96"
                fill="none" stroke="#55b7ff" stroke-width="6"/>
          <path d="M104 96 l9 -8 1 12" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'hero_sweep' => %q{
          <path d="M8 94 C35 89 47 35 83 39 C112 42 120 73 151 25"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
        },
        'vertical_rise' => %q{
          <path d="M42 104 C52 86 58 78 70 72 C82 66 88 51 93 13"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M93 13 l-8 10 12 0" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'corner_flyby' => %q{
          <path d="M7 96 C39 92 44 87 48 68 C51 43 72 31 151 25"
                fill="none" stroke="#55b7ff" stroke-width="6"/>
        },
        'facade_arc' => %q{
          <path d="M18 86 C42 29 119 29 143 86"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M47 91 L47 82 M113 91 L113 82"
                stroke="#65d17a" stroke-width="4"/>
        },
        'detail_push' => %q{
          <path d="M12 95 L136 39"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M136 39 l-12 -1 6 10" fill="none" stroke="#55b7ff" stroke-width="4"/>
          <circle cx="131" cy="42" r="13" fill="none" stroke="#f5b642" stroke-width="3"/>
        },
        'straight' => %q{
          <path d="M8 92 L151 29"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <circle cx="8" cy="92" r="5" fill="#65d17a"/>
          <circle cx="151" cy="29" r="5" fill="#ff6961"/>
        },
        's_curve' => %q{
          <path d="M7 87 C48 20 60 112 98 63 C119 37 129 45 153 22"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
        },
        'rising' => %q{
          <path d="M9 96 C49 95 81 72 104 48 C120 31 135 22 151 15"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M151 15 l-12 2 8 9" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'perimeter' => %q{
          <path d="M15 93 L15 20 L145 20 L145 93 L15 93"
                fill="none" stroke="#55b7ff" stroke-width="5" stroke-linejoin="round"/>
        },
        'interior_push' => %q{
          <path d="M18 103 L80 60 L139 60"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M139 60 l-11 -5 3 11" fill="none" stroke="#55b7ff" stroke-width="4"/>
        },
        'room_reveal' => %q{
          <path d="M13 101 C29 83 42 68 62 59 C88 47 118 48 147 32"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
          <path d="M20 27 L20 101 L144 101"
                fill="none" stroke="#697586" stroke-width="2"/>
        },
        'interior_diagonal' => %q{
          <rect x="16" y="20" width="128" height="82" rx="3"
                fill="none" stroke="#697586" stroke-width="2"/>
          <path d="M24 94 C55 78 84 56 136 28"
                fill="none" stroke="#55b7ff" stroke-width="5"/>
        }
      }

      %Q{
        <svg viewBox="0 0 160 120" aria-hidden="true">
          #{common}
          #{paths[kind] || paths['straight']}
        </svg>
      }
    end

    def gallery_html
      cards = GALLERY_CARDS.map do |card|
        {
          name: card[:name],
          category: card[:category],
          desc: card[:desc],
          svg: gallery_svg(card[:preview])
        }
      end

      cards_json = JSON.generate(cards)
      qualities_json = JSON.generate(QUALITIES)
      framings_json = JSON.generate(FRAMINGS)

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            * { box-sizing: border-box; }
            body {
              margin: 0;
              font-family: "Segoe UI", Arial, sans-serif;
              background: #11151b;
              color: #edf2f7;
              overflow: hidden;
            }
            .top {
              height: 86px;
              padding: 16px 20px;
              border-bottom: 1px solid #2a3442;
              background: #161c24;
              display: flex;
              align-items: center;
              justify-content: space-between;
              gap: 18px;
            }
            .title h1 {
              font-size: 20px;
              margin: 0 0 4px;
              font-weight: 650;
            }
            .title p {
              margin: 0;
              color: #9da9b7;
              font-size: 12px;
            }
            .filters {
              display: flex;
              gap: 10px;
            }
            select {
              color: #eef4fb;
              background: #202936;
              border: 1px solid #394657;
              border-radius: 8px;
              padding: 9px 30px 9px 10px;
              outline: none;
              min-width: 155px;
            }
            .body {
              height: calc(100vh - 158px);
              overflow-y: auto;
              padding: 16px 18px 20px;
            }
            .category {
              margin: 8px 4px 10px;
              color: #b5c0cd;
              font-size: 12px;
              font-weight: 700;
              letter-spacing: .8px;
            }
            .grid {
              display: grid;
              grid-template-columns: repeat(4, minmax(175px, 1fr));
              gap: 12px;
              margin-bottom: 20px;
            }
            .card {
              border: 1px solid #2f3a48;
              border-radius: 12px;
              background: #181f29;
              overflow: hidden;
              cursor: pointer;
              transition: border-color .12s ease, transform .12s ease, background .12s ease;
              min-height: 212px;
            }
            .card:hover {
              border-color: #5d7a98;
              transform: translateY(-1px);
              background: #1c2531;
            }
            .card.selected {
              border: 2px solid #53b7ff;
              box-shadow: 0 0 0 2px rgba(83,183,255,.14);
              background: #1a2835;
            }
            .preview {
              height: 122px;
              background:
                radial-gradient(circle at 50% 45%, #263241 0%, #1c2530 58%, #171e27 100%);
              border-bottom: 1px solid #2b3542;
              padding: 5px 10px;
            }
            .preview svg { width: 100%; height: 100%; }
            .info { padding: 10px 11px 12px; }
            .name {
              font-size: 13px;
              font-weight: 650;
              line-height: 1.25;
              margin-bottom: 5px;
            }
            .desc {
              color: #9eabba;
              font-size: 11px;
              line-height: 1.35;
            }
            .bottom {
              height: 72px;
              padding: 12px 18px;
              border-top: 1px solid #2a3442;
              background: #161c24;
              display: flex;
              align-items: center;
              justify-content: space-between;
              gap: 12px;
            }
            .selectedText {
              font-size: 12px;
              color: #aeb9c5;
              min-width: 0;
            }
            .selectedText strong {
              color: #fff;
              display: block;
              font-size: 13px;
              white-space: nowrap;
              overflow: hidden;
              text-overflow: ellipsis;
              max-width: 480px;
            }
            button {
              border: 0;
              border-radius: 9px;
              padding: 11px 18px;
              font-weight: 700;
              cursor: pointer;
            }
            #cancel {
              background: #293342;
              color: #d7dee7;
            }
            #create {
              background: #1594e8;
              color: white;
              min-width: 150px;
            }
            #create:disabled {
              opacity: .45;
              cursor: default;
            }
            .actions { display: flex; gap: 8px; }
          </style>
        </head>
        <body>
          <div class="top">
            <div class="title">
              <h1>🎬 Auto Cinematic Rota Galerisi</h1>
              <p>Rotanın şeklini gör, şablonu seç, kalite ve kadrajı belirle.</p>
            </div>
            <div class="filters">
              <select id="quality" title="Kalite / Hız"></select>
              <select id="framing" title="Kadraj"></select>
            </div>
          </div>

          <div class="body" id="gallery"></div>

          <div class="bottom">
            <div class="selectedText">
              Seçili rota
              <strong id="selectedName">Henüz rota seçilmedi</strong>
            </div>
            <div class="actions">
              <button id="cancel">İptal</button>
              <button id="create" disabled>Bu Rotayı Oluştur</button>
            </div>
          </div>

          <script>
            const cards = #{cards_json};
            const qualities = #{qualities_json};
            const framings = #{framings_json};

            let selected = null;

            const gallery = document.getElementById('gallery');
            const quality = document.getElementById('quality');
            const framing = document.getElementById('framing');
            const selectedName = document.getElementById('selectedName');
            const createButton = document.getElementById('create');

            qualities.forEach(v => {
              const o = document.createElement('option');
              o.value = v;
              o.textContent = 'Kalite: ' + v;
              if (v === 'Sinematik') o.selected = true;
              quality.appendChild(o);
            });

            framings.forEach(v => {
              const o = document.createElement('option');
              o.value = v;
              o.textContent = 'Kadraj: ' + v;
              if (v === 'Dengeli') o.selected = true;
              framing.appendChild(o);
            });

            const groups = [...new Set(cards.map(c => c.category))];

            groups.forEach(group => {
              const heading = document.createElement('div');
              heading.className = 'category';
              heading.textContent = group;
              gallery.appendChild(heading);

              const grid = document.createElement('div');
              grid.className = 'grid';

              cards.filter(c => c.category === group).forEach(card => {
                const el = document.createElement('div');
                el.className = 'card';
                el.innerHTML = `
                  <div class="preview">${card.svg}</div>
                  <div class="info">
                    <div class="name">${card.name}</div>
                    <div class="desc">${card.desc}</div>
                  </div>
                `;

                el.addEventListener('click', () => {
                  document.querySelectorAll('.card.selected')
                    .forEach(x => x.classList.remove('selected'));
                  el.classList.add('selected');
                  selected = card.name;
                  selectedName.textContent = card.name;
                  createButton.disabled = false;
                });

                grid.appendChild(el);
              });

              gallery.appendChild(grid);
            });

            document.getElementById('cancel').addEventListener('click', () => {
              sketchup.auto_cinematic_cancel();
            });

            createButton.addEventListener('click', () => {
              if (!selected) return;
              createButton.disabled = true;
              sketchup.auto_cinematic_select(JSON.stringify({
                template: selected,
                quality: quality.value,
                framing: framing.value
              }));
            });
          </script>
        </body>
        </html>
      HTML
    end

    def open
      controller = gallery_precheck
      return unless controller

      # Tek pencere örneği: düğmeye tekrar basılırsa eskisini öne getir.
      if defined?(@gallery_dialog) && @gallery_dialog
        begin
          if @gallery_dialog.visible?
            @gallery_dialog.bring_to_front
            return
          end
        rescue StandardError
        end
      end

      @gallery_dialog = UI::HtmlDialog.new(
        dialog_title: 'Auto Cinematic Rota Galerisi',
        preferences_key: 'DroneFlightRigAutoCinematicGallery',
        scrollable: false,
        resizable: true,
        width: 980,
        height: 760,
        left: 140,
        top: 100,
        min_width: 760,
        min_height: 560,
        style: UI::HtmlDialog::STYLE_DIALOG
      )

      @gallery_dialog.set_html(gallery_html)

      @gallery_dialog.add_action_callback('auto_cinematic_cancel') do |_context|
        begin
          @gallery_dialog.close if @gallery_dialog
        rescue StandardError
        end
      end

      @gallery_dialog.add_action_callback('auto_cinematic_select') do |_context, payload|
        begin
          data = JSON.parse(payload.to_s)

          template = data['template'].to_s.strip
          quality_name = data['quality'].to_s.strip
          framing_name = data['framing'].to_s.strip

          unless TEMPLATES.include?(template)
            UI.messagebox("Geçerli bir sinematik şablon seçilmedi:\n#{template}")
            next
          end

          quality_name = 'Sinematik' unless QUALITIES.include?(quality_name)
          framing_name = 'Dengeli' unless FRAMINGS.include?(framing_name)

          begin
            @gallery_dialog.close if @gallery_dialog
          rescue StandardError
          end

          DroneFlightRig::Guard.defer(0.05) {
            process_gallery_selection(
              template,
              quality_name,
              framing_name
            )
          }
        rescue StandardError => e
          UI.messagebox(
            "Rota galeri seçimi okunamadı:\n\n#{e.message}"
          )
        end
      end

      @gallery_dialog.show
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Gallery] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Auto Cinematic galeri penceresi açılamadı:\n\n#{e.message}"
      )
    end

    def process_gallery_selection(template, quality_name, framing_name)
      # İşlem anında şartları tekrar doğrula. Kullanıcı galeri açıkken
      # Drone'u durdurmuş veya odak kilidini kapatmış olabilir.
      controller = gallery_precheck
      return unless controller

      quality = QUALITY[quality_name] || QUALITY['Sinematik']
      framing_name = 'Dengeli' unless FRAMINGS.include?(framing_name)

      context = build_context(template)
      return unless context

      context[:framing] = framing_name

      samples = generate_samples(template, context)

      if samples.nil? || samples.length < 2
        UI.messagebox('Şablon rotası oluşturulamadı.')
        return
      end

      total = controller.rev13_route_length(samples)

      if total <= 0.000001
        UI.messagebox('Oluşturulan rota çok kısa.')
        return
      end

      scene_count =
        automatic_scene_count(
          template,
          total,
          quality
        )

      duration =
        estimated_duration(
          total,
          scene_count,
          quality
        )

      route_group =
        controller.rev13_create_physical_route(
          samples,
          total
        )

      route_group.name =
        "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'auto_cinematic',
        true
      )
      route_group.set_attribute(
        'DroneFlightRigRoute',
        'template',
        template
      )
      route_group.set_attribute(
        'DroneFlightRigRoute',
        'quality',
        quality_name
      )
      route_group.set_attribute(
        'DroneFlightRigRoute',
        'framing',
        framing_name
      )
      route_group.set_attribute(
        'DroneFlightRigRoute',
        'planned_scene_count',
        scene_count
      )

      answer =
        UI.messagebox(
          "AUTO CINEMATIC ÖNİZLEME HAZIR\n\n" \
          "Şablon: #{template}\n" \
          "Kalite: #{quality_name}\n" \
          "Kadraj: #{framing_name}\n" \
          "Rota uzunluğu: #{total.to_l}\n" \
          "Otomatik Scene: #{scene_count}\n" \
          "Tahmini süre: #{format('%.1f', duration)} sn\n\n" \
          "Fiziksel rota çizgisi modelde oluşturuldu.\n" \
          "Bu rota üzerinde Scene'ler oluşturulsun mu?",
          MB_YESNO
        )

      unless answer == IDYES
        Sketchup.status_text =
          'Auto Cinematic rota önizlemesi bırakıldı; Scene oluşturulmadı.'
        return
      end

      created =
        create_scenes(
          controller,
          samples,
          scene_count,
          route_group,
          template,
          quality_name,
          quality
        )

      Sketchup.status_text =
        "🎬 Auto Cinematic hazır | #{template} | #{created} Scene"

      UI.messagebox(
        "AUTO CINEMATIC TAMAMLANDI\n\n" \
        "#{created} Scene oluşturuldu.\n" \
        "Profil: #{quality_name}\n" \
        "Kadraj: #{framing_name}"
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic REV21] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Auto Cinematic sırasında hata oluştu:\n\n#{e.message}"
      )
    end
  end
end


# ============================================================================
# REV21 SECOND-GENERATION CINEMATIC ROUTE ENGINE
#
# - Existing Rev21 routes stay continuous.
# - ONLY the new "Edit" templates use multi-segment / softened CUT logic.
# - Gallery gains a 15 sec / 30 sec target-duration option for ALL routes.
# - Scene timing is fitted to the requested total duration.
# - New Edit templates create physically separated route segments.
# - CUT entry scenes use a very short softened transition instead of a
#   completely instantaneous hard cut.
# - New Edit route previews and actual route geometry share the same
#   normalized control-point definitions.
# ============================================================================

module DroneFlightRig
  module AutoCinematic
    TARGET_DURATIONS_REV21 = ['15 sn', '30 sn'].freeze

    EDIT_ROUTE_DEFS_REV21 = {
      'Edit - 3 Cut Building Reveal' => {
        category: 'EDİT / SOSYAL',
        desc: 'Üç ayrı kamera segmentiyle geniş plan, çapraz hero ve yakın final.',
        segments: [
          [[-1.40, -0.95, -0.18], [-1.05, -0.65, -0.12], [-0.55, -0.30, -0.05], [-0.18, -0.12, 0.04]],
          [[-0.95,  0.95,  0.02], [-0.50,  0.72,  0.08], [ 0.25,  0.38,  0.20], [ 0.78,  0.08, 0.30]],
          [[ 0.40, -0.78,  0.12], [ 0.62, -0.55,  0.16], [ 0.82, -0.30,  0.22], [ 0.98, -0.12, 0.28]]
        ]
      },
      'Edit - Whip Pan Reveal' => {
        category: 'EDİT / SOSYAL',
        desc: 'Yan kadrajdan hızlı geçiş, yumuşatılmış cut ve karşı açı reveal.',
        segments: [
          [[-1.25, -1.00, -0.08], [-0.85, -0.82, -0.03], [-0.35, -0.62, 0.05], [0.12, -0.44, 0.10]],
          [[-0.22,  1.05,  0.02], [ 0.18,  0.92,  0.08], [ 0.72,  0.58, 0.17], [1.18,  0.30, 0.22]]
        ]
      },
      'Edit - Punch In Hero' => {
        category: 'EDİT / SOSYAL',
        desc: 'Geniş hero çekiminden ani ama yumuşatılmış yakın plan punch-in.',
        segments: [
          [[-1.35, -0.58, 0.08], [-0.95, -0.46, 0.10], [-0.58, -0.30, 0.12], [-0.30, -0.16, 0.14]],
          [[-0.58, -0.22, 0.14], [-0.44, -0.17, 0.15], [-0.30, -0.10, 0.16], [-0.18, -0.04, 0.17]]
        ]
      },
      'Edit - Detail To Wide' => {
        category: 'EDİT / SOSYAL',
        desc: 'Yakın mimari detaydan cut ile geniş yapısal establishing plana çıkar.',
        segments: [
          [[-0.22, -0.15, 0.10], [-0.18, -0.10, 0.13], [-0.14, -0.05, 0.16], [-0.12, 0.02, 0.18]],
          [[-0.70,  0.95, 0.32], [-0.95,  0.80, 0.36], [-1.18,  0.55, 0.42], [-1.35, 0.20, 0.48]]
        ]
      },
      'Edit - Low High Snap' => {
        category: 'EDİT / SOSYAL',
        desc: 'Alçak dramatik açıdan üst açıya cut; sosyal medya reveal ritmi.',
        segments: [
          [[-0.92, -0.58, -0.48], [-0.70, -0.50, -0.34], [-0.45, -0.34, -0.22], [-0.20, -0.18, -0.10]],
          [[ 0.28,  0.72,  0.88], [ 0.46,  0.62,  0.74], [ 0.70,  0.42,  0.60], [ 0.92,  0.18,  0.48]]
        ]
      },
      'Edit - Side Swipe Cut' => {
        category: 'EDİT / SOSYAL',
        desc: 'Bir cepheyi yatay tarar, cut sonrası ters taraftan ikinci swipe yapar.',
        segments: [
          [[-0.72, -1.25, 0.05], [-0.46, -0.78, 0.06], [-0.20, -0.32, 0.08], [0.02, 0.08, 0.10]],
          [[ 0.62,  1.22, 0.12], [ 0.42,  0.74, 0.14], [ 0.18,  0.30, 0.16], [-0.05,-0.10, 0.18]]
        ]
      },
      'Edit - Speed Ramp Orbit Cut' => {
        category: 'EDİT / SOSYAL',
        desc: 'Kısa orbit parçası, cut ve karşı tarafta ikinci hızlı orbit segmenti.',
        segments: [
          [[-0.95, -0.78, 0.02], [-1.10, -0.30, 0.06], [-0.95, 0.28, 0.12], [-0.58, 0.68, 0.18]],
          [[ 0.88,  0.82, 0.20], [ 1.04,  0.36, 0.24], [ 0.92,-0.20, 0.26], [ 0.58,-0.70, 0.28]]
        ]
      },
      'Edit - Snap Zoom Arc' => {
        category: 'EDİT / SOSYAL',
        desc: 'Yay hareketini yakın kadrajlı ikinci açıyla birleştiren edit rotası.',
        segments: [
          [[-1.05, -0.62, 0.04], [-0.82, -0.92, 0.10], [-0.30, -1.00, 0.16], [0.08,-0.82,0.20]],
          [[ 0.42, -0.40, 0.12], [ 0.55, -0.28, 0.14], [ 0.66, -0.10, 0.16], [0.72, 0.08,0.18]]
        ]
      },
      'Edit - Roof To Facade' => {
        category: 'EDİT / MİMARİ',
        desc: 'Çatı establishing planından ana cephe hero kadrajına yumuşak cut.',
        segments: [
          [[-0.85, 0.18, 1.05], [-0.62, 0.10, 0.90], [-0.36, 0.02, 0.75], [-0.12,-0.02,0.62]],
          [[-1.10,-0.18, 0.10], [-0.84,-0.14, 0.08], [-0.56,-0.08, 0.08], [-0.30,-0.02,0.10]]
        ]
      },
      'Edit - Entrance Detail Cut' => {
        category: 'EDİT / MİMARİ',
        desc: 'Genel cepheden giriş detayına geçer; proje tanıtımı için güçlü final.',
        segments: [
          [[-1.18, -0.62, 0.18], [-0.88,-0.48,0.16], [-0.56,-0.30,0.14], [-0.28,-0.12,0.12]],
          [[-0.42, -0.10,-0.08], [-0.32,-0.08,-0.05], [-0.22,-0.05,-0.02], [-0.14,-0.02,0.00]]
        ]
      },
      'Edit - Facade Pair Cut' => {
        category: 'EDİT / MİMARİ',
        desc: 'İki farklı cepheyi iki temiz segment olarak art arda gösterir.',
        segments: [
          [[-0.70,-1.18,0.15], [-0.52,-0.82,0.14], [-0.30,-0.42,0.14], [-0.08,-0.10,0.14]],
          [[ 0.68, 1.18,0.18], [ 0.50, 0.82,0.18], [ 0.28, 0.40,0.18], [ 0.06, 0.08,0.18]]
        ]
      },
      'Edit - Corner Pair Reveal' => {
        category: 'EDİT / MİMARİ',
        desc: 'Karşılıklı iki köşeyi parallax hissiyle ayrı segmentlerde tanıtır.',
        segments: [
          [[-1.10,-0.82,-0.02], [-0.76,-0.92,0.04], [-0.34,-0.72,0.10], [-0.04,-0.40,0.16]],
          [[ 1.08, 0.82, 0.22], [ 0.78, 0.94,0.24], [ 0.38, 0.74,0.26], [ 0.06, 0.42,0.28]]
        ]
      },
      'Edit - Interior Door Cut' => {
        category: 'EDİT / İÇ MEKAN',
        desc: 'Kapı eşiği yaklaşımı ve cut sonrası oda içi reveal.',
        segments: [
          [[-1.12,-0.18,0.02], [-0.80,-0.14,0.02], [-0.48,-0.10,0.02], [-0.20,-0.04,0.03]],
          [[-0.30, 0.68,0.05], [-0.12, 0.52,0.06], [ 0.16, 0.32,0.08], [ 0.38,0.10,0.10]]
        ]
      },
      'Edit - Interior Detail Wide' => {
        category: 'EDİT / İÇ MEKAN',
        desc: 'Mobilya/malzeme detayından oda geneline geçen iç mimari edit.',
        segments: [
          [[-0.20,-0.18,-0.02], [-0.16,-0.12,0.00], [-0.12,-0.06,0.02], [-0.08,0.00,0.04]],
          [[-0.82, 0.72,0.18], [-0.64, 0.58,0.18], [-0.42, 0.34,0.16], [-0.18,0.10,0.14]]
        ]
      },
      'Edit - Interior Opposite Corners' => {
        category: 'EDİT / İÇ MEKAN',
        desc: 'İki karşı köşeyi art arda göstererek mekân hacmini okunur kılar.',
        segments: [
          [[-0.78,-0.78,0.12], [-0.60,-0.56,0.12], [-0.38,-0.34,0.12], [-0.16,-0.12,0.12]],
          [[ 0.78, 0.78,0.16], [ 0.58, 0.56,0.16], [ 0.36, 0.34,0.16], [ 0.14, 0.12,0.16]]
        ]
      },
      'Edit - Interior Ceiling Floor' => {
        category: 'EDİT / İÇ MEKAN',
        desc: 'Tavan karakterinden zemin/mobilya düzenine iki aşamalı tanıtım.',
        segments: [
          [[-0.50,0.10,0.62], [-0.38,0.08,0.52], [-0.24,0.05,0.42], [-0.10,0.02,0.32]],
          [[-0.46,-0.12,-0.16], [-0.34,-0.10,-0.10], [-0.22,-0.06,-0.04], [-0.10,-0.02,0.02]]
        ]
      },
      'Edit - Parallax Triple' => {
        category: 'EDİT / YARATICI',
        desc: 'Üç farklı parallax açısını kısa segmentlerle art arda bağlar.',
        segments: [
          [[-0.92,-0.92,0.02], [-0.72,-0.70,0.06], [-0.50,-0.46,0.10], [-0.28,-0.24,0.14]],
          [[-0.80, 0.18,0.16], [-0.52, 0.26,0.18], [-0.22, 0.30,0.20], [ 0.08,0.28,0.22]],
          [[ 0.32, 0.92,0.26], [ 0.52, 0.72,0.28], [ 0.72, 0.48,0.30], [ 0.92,0.20,0.32]]
        ]
      },
      'Edit - Creative Match Cut' => {
        category: 'EDİT / YARATICI',
        desc: 'Benzer kompozisyonu iki farklı açıdan eşleyerek modern match-cut hissi.',
        segments: [
          [[-0.92,-0.48,0.18], [-0.68,-0.36,0.18], [-0.42,-0.22,0.18], [-0.18,-0.08,0.18]],
          [[ 0.92, 0.48,0.18], [ 0.68, 0.36,0.18], [ 0.42, 0.22,0.18], [ 0.18, 0.08,0.18]]
        ]
      }
    }.freeze unless const_defined?(:EDIT_ROUTE_DEFS_REV21, false)

    module_function

    # ----------------------------------------------------------------------
    # Shared normalized curve engine
    # ----------------------------------------------------------------------
    def rev19_bezier_scalar(a, b, c, d, t)
      u = 1.0 - t
      (u*u*u*a) + (3.0*u*u*t*b) + (3.0*u*t*t*c) + (t*t*t*d)
    end

    def rev19_curve_local(control_points, t)
      a, b, c, d = control_points
      [
        rev19_bezier_scalar(a[0], b[0], c[0], d[0], t),
        rev19_bezier_scalar(a[1], b[1], c[1], d[1], t),
        rev19_bezier_scalar(a[2], b[2], c[2], d[2], t)
      ]
    end

    def rev19_world_from_local(center, basis, dims, xyz)
      horizontal = [dims[:horizontal] * 0.78, 1.5.m.to_f].max
      vertical   = [dims[:height] * 0.90, 1.0.m.to_f].max

      offset_point(
        center,
        basis,
        xyz[0] * horizontal,
        xyz[1] * horizontal,
        xyz[2] * vertical
      )
    end

    def rev19_dynamic_look(center, basis, dims, segment_index, t)
      # Cuts use different compositional anchors; this prevents every shot
      # feeling like a constant center-facing orbit.
      horizontal = dims[:horizontal]
      vertical   = dims[:height]

      side =
        case segment_index % 3
        when 0 then -0.10 + 0.18 * t
        when 1 then  0.12 - 0.20 * t
        else        -0.05 + 0.10 * t
        end

      forward =
        case segment_index % 2
        when 0 then -0.06 + 0.10 * t
        else         0.06 - 0.08 * t
        end

      up =
        -0.03 + 0.10 * t

      Geom::Point3d.new(
        center.x +
          basis[:fx] * (forward * horizontal) +
          basis[:rx] * (side * horizontal),
        center.y +
          basis[:fy] * (forward * horizontal) +
          basis[:ry] * (side * horizontal),
        center.z + up * vertical
      )
    end

    def rev19_edit_segments(template, context)
      definition = EDIT_ROUTE_DEFS_REV21[template]
      return nil unless definition

      dims = dimensions(context)
      center = framing_target(context)
      basis = route_basis(context, dims)

      definition[:segments].each_with_index.map do |control_points, segment_index|
        samples = []

        41.times do |i|
          t = i / 40.0
          local = rev19_curve_local(control_points, t)
          point = rev19_world_from_local(center, basis, dims, local)
          look_at = rev19_dynamic_look(center, basis, dims, segment_index, t)

          sample = look_sample(point, look_at)
          sample[:rev19_segment] = segment_index
          sample[:rev19_cut_before] = (segment_index > 0 && i == 0)
          samples << sample
        end

        samples
      end
    end

    def rev19_edit_template?(template)
      EDIT_ROUTE_DEFS_REV21.key?(template)
    end

    # ----------------------------------------------------------------------
    # Improve the Rev21 social routes so the real curves better match cards.
    # These are still CONTINUOUS routes, not edit/CUT routes.
    # ----------------------------------------------------------------------
    def social_hero_sweep(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)

      cps = [
        [-1.22, -0.92, -0.18],
        [-0.72, -1.02, -0.08],
        [ 0.18,  0.64,  0.16],
        [ 1.05,  0.95,  0.38]
      ]

      samples = []
      121.times do |i|
        t = i / 120.0
        local = rev19_curve_local(cps, t)
        p = rev19_world_from_local(center, basis, dims, local)
        look = rev19_dynamic_look(center, basis, dims, 1, t)
        samples << look_sample(p, look)
      end
      samples
    end

    def social_vertical_rise(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)

      cps = [
        [-0.55, -0.62, -0.56],
        [-0.34, -0.48, -0.28],
        [-0.10, -0.20,  0.40],
        [ 0.10,  0.08,  0.92]
      ]

      samples = []
      111.times do |i|
        t = i / 110.0
        local = rev19_curve_local(cps, t)
        p = rev19_world_from_local(center, basis, dims, local)
        look = rev19_dynamic_look(center, basis, dims, 2, t)
        samples << look_sample(p, look)
      end
      samples
    end

    def social_corner_flyby(context, dims)
      center = framing_target(context)
      basis = route_basis(context, dims)

      cps = [
        [-1.22, -1.05, -0.10],
        [-0.58, -1.08, -0.02],
        [-0.05, -0.30,  0.14],
        [ 1.15,  0.55,  0.28]
      ]

      samples = []
      121.times do |i|
        t = i / 120.0
        local = rev19_curve_local(cps, t)
        p = rev19_world_from_local(center, basis, dims, local)
        look = rev19_dynamic_look(center, basis, dims, 0, t)
        samples << look_sample(p, look)
      end
      samples
    end

    # ----------------------------------------------------------------------
    # Gallery: actual edit route definitions -> actual visual paths
    # ----------------------------------------------------------------------
    def rev19_edit_svg(template)
      definition = EDIT_ROUTE_DEFS_REV21[template]
      return gallery_svg('straight') unless definition

      paths = definition[:segments].each_with_index.map do |segment, idx|
        pts = []
        31.times do |i|
          t = i / 30.0
          xyz = rev19_curve_local(segment, t)

          # local right -> SVG x ; forward + height -> SVG y impression
          x = 80.0 + xyz[1] * 48.0 + xyz[0] * 18.0
          y = 65.0 - xyz[0] * 25.0 - xyz[2] * 35.0

          pts << [x, y]
        end

        d = pts.each_with_index.map { |(x,y), i|
          "#{i == 0 ? 'M' : 'L'}#{format('%.1f', x)} #{format('%.1f', y)}"
        }.join(' ')

        %Q{<path d="#{d}" fill="none" stroke="#55b7ff" stroke-width="5" stroke-linecap="round"/>}
      end.join

      cuts = ''
      if definition[:segments].length > 1
        definition[:segments][1..-1].each do |segment|
          xyz = segment[0]
          x = 80.0 + xyz[1] * 48.0 + xyz[0] * 18.0
          y = 65.0 - xyz[0] * 25.0 - xyz[2] * 35.0

          cuts << %Q{
            <circle cx="#{format('%.1f', x)}" cy="#{format('%.1f', y)}"
                    r="7" fill="#11151b" stroke="#ff6961" stroke-width="3"/>
            <path d="M#{format('%.1f', x-4)} #{format('%.1f', y-4)}
                     L#{format('%.1f', x+4)} #{format('%.1f', y+4)}
                     M#{format('%.1f', x+4)} #{format('%.1f', y-4)}
                     L#{format('%.1f', x-4)} #{format('%.1f', y+4)}"
                  stroke="#ff6961" stroke-width="2"/>
          }
        end
      end

      %Q{
        <svg viewBox="0 0 160 120" aria-hidden="true">
          <rect x="30" y="26" width="100" height="68" rx="9"
                fill="#232a35" stroke="#697586" stroke-width="2"/>
          <circle cx="80" cy="60" r="5" fill="#f5b642"/>
          #{paths}
          #{cuts}
        </svg>
      }
    end

    def rev19_gallery_cards
      old_cards = GALLERY_CARDS.map { |c| c.dup }

      edit_cards = EDIT_ROUTE_DEFS_REV21.map do |name, data|
        {
          name: name,
          category: data[:category],
          desc: data[:desc],
          preview: nil,
          rev19_edit: true
        }
      end

      old_cards + edit_cards
    end

    def rev19_all_templates
      TEMPLATES + EDIT_ROUTE_DEFS_REV21.keys
    end

    # ----------------------------------------------------------------------
    # Physical route creation for segmented edit templates.
    # ----------------------------------------------------------------------
    def rev19_segmented_route_group(segments, template)
      model = Sketchup.active_model
      stamp = Time.now.strftime('%Y%m%d_%H%M%S')

      model.start_operation('Auto Cinematic Edit Rota', true)

      group = model.entities.add_group
      group.name = "AUTO_EDIT_#{safe_template_name(template)}_#{stamp}"

      segments.each_with_index do |samples, segment_index|
        samples.each_cons(2) do |a, b|
          next if a[:point].distance(b[:point]) <= 0.000001
          edge = group.entities.add_line(a[:point], b[:point])
          if edge.respond_to?(:set_attribute)
            edge.set_attribute('DroneFlightRigRoute', 'segment', segment_index)
          end
        end
      end

      group.set_attribute('DroneFlightRigRoute', 'recorded_at', stamp)
      group.set_attribute('DroneFlightRigRoute', 'auto_cinematic', true)
      group.set_attribute('DroneFlightRigRoute', 'edit_route', true)
      group.set_attribute('DroneFlightRigRoute', 'template', template)
      group.set_attribute('DroneFlightRigRoute', 'segment_count', segments.length)

      model.commit_operation
      group
    rescue StandardError
      model.abort_operation if model
      raise
    end

    def rev19_segment_length(samples)
      length = 0.0
      samples.each_cons(2) { |a,b| length += a[:point].distance(b[:point]) }
      length
    end

    def rev19_total_segment_length(segments)
      segments.inject(0.0) { |sum, s| sum + rev19_segment_length(s) }
    end

    # ----------------------------------------------------------------------
    # Duration-driven scene count and timing.
    # ----------------------------------------------------------------------
    def rev19_target_seconds(duration_name)
      duration_name.to_s.start_with?('30') ? 30.0 : 15.0
    end

    def rev19_scene_count_for_duration(duration_seconds, quality_name, edit: false)
      scenes_per_second =
        case quality_name
        when 'Sosyal Medya' then 1.45
        when 'Hızlı' then 1.70
        when 'Ultra Sinematik' then 2.70
        else 2.10
        end

      scenes_per_second *= 0.90 if edit

      count = (duration_seconds * scenes_per_second).round
      min_count = edit ? 14 : 16
      max_count = duration_seconds >= 30.0 ? 100 : 58

      [[count, min_count].max, max_count].min
    end

    def rev19_allocate_segment_counts(segments, total_count)
      lengths = segments.map { |s| rev19_segment_length(s) }
      total = lengths.inject(0.0, :+)

      return Array.new(segments.length, [4, total_count / [segments.length,1].max].max) if total <= 0.000001

      counts = lengths.map do |len|
        [(total_count * len / total).round, 4].max
      end

      while counts.inject(0, :+) > total_count
        idx = counts.each_index.select { |i| counts[i] > 4 }.max_by { |i| counts[i] }
        break unless idx
        counts[idx] -= 1
      end

      while counts.inject(0, :+) < total_count
        idx = lengths.each_index.max_by { |i| lengths[i] / counts[i].to_f }
        counts[idx] += 1
      end

      counts
    end

    def rev19_add_page(model, source_camera, eye, target, name, route_group)
      page = model.pages.add(name, PAGE_USE_CAMERA)
      page.use_camera = true

      camera = page.camera
      camera.perspective = true
      camera.set(eye, target, Geom::Vector3d.new(0.0, 0.0, 1.0))
      camera.fov = (source_camera.perspective? ? source_camera.fov : 35.0)
      camera.aspect_ratio = source_camera.aspect_ratio

      if route_group &&
         route_group.valid? &&
         page.respond_to?(:set_drawingelement_visibility)
        begin
          page.use_hidden_objects = true if page.respond_to?(:use_hidden_objects=)
          page.set_drawingelement_visibility(route_group, false)
        rescue StandardError
        end
      end

      page
    end

    def rev19_set_page_time(page, transition, delay)
      if page.respond_to?(:transition_time=)
        begin
          page.transition_time = [transition, 0.04].max
        rescue StandardError
        end
      end

      if page.respond_to?(:delay_time=)
        begin
          page.delay_time = [delay, 0.0].max
        rescue StandardError
        end
      end
    end

    def rev19_create_continuous_scenes(controller, samples, scene_count, route_group,
                                        template, quality_name, duration_seconds)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      cumulative = controller.rev13_build_cumulative(samples)
      total = cumulative[-1]
      stamp = Time.now.strftime('%H%M%S')

      # Small endpoint holds; remainder is divided across transitions.
      endpoint_pause = quality_name == 'Ultra Sinematik' ? 0.65 : 0.35
      total_pause = endpoint_pause * 2.0
      transition_budget = [duration_seconds - total_pause, duration_seconds * 0.80].max
      base_transition = transition_budget / [scene_count - 1, 1].max

      model.start_operation('Rev21 Süreli Auto Cinematic Scene', true)

      scene_count.times do |index|
        normalized = scene_count <= 1 ? 0.0 : index.to_f / (scene_count - 1).to_f
        distance = total * normalized
        sample = controller.rev13_interpolated_sample(samples, cumulative, distance)

        page = rev19_add_page(
          model,
          source_camera,
          sample[:point],
          controller.rev13_scene_camera_target(sample),
          format('AUTO_%s_%s_%03d', safe_template_name(template), stamp, index + 1),
          route_group
        )

        # Mild ease at the first/last 12% but still fit the total duration.
        edge = (Math.cos(Math::PI * normalized).abs) ** 5
        transition = base_transition * (1.0 + 0.12 * edge)
        delay = (index == 0 || index == scene_count - 1) ? endpoint_pause : 0.0
        rev19_set_page_time(page, transition, delay)
      end

      model.commit_operation
      scene_count
    rescue StandardError
      model.abort_operation if model
      raise
    end

    def rev19_create_edit_scenes(controller, segments, total_count, route_group,
                                  template, quality_name, duration_seconds)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      stamp = Time.now.strftime('%H%M%S')
      counts = rev19_allocate_segment_counts(segments, total_count)

      cut_count = [segments.length - 1, 0].max
      softened_cut = duration_seconds >= 30.0 ? 0.16 : 0.11
      endpoint_pause = duration_seconds >= 30.0 ? 0.45 : 0.28

      total_pause = endpoint_pause * 2.0
      cut_budget = cut_count * softened_cut

      normal_transition_count =
        counts.each_with_index.inject(0) { |sum, (count, idx)|
          sum + [count - 1, 0].max
        }

      normal_budget =
        [duration_seconds - total_pause - cut_budget, duration_seconds * 0.72].max

      base_transition =
        normal_budget / [normal_transition_count, 1].max

      model.start_operation('Rev21 Edit Scene Oluştur', true)

      global_index = 0

      segments.each_with_index do |segment, segment_index|
        count = counts[segment_index]
        cumulative = controller.rev13_build_cumulative(segment)
        total = cumulative[-1]

        count.times do |i|
          normalized = count <= 1 ? 0.0 : i.to_f / (count - 1).to_f
          sample = controller.rev13_interpolated_sample(segment, cumulative, total * normalized)

          global_index += 1

          page = rev19_add_page(
            model,
            source_camera,
            sample[:point],
            controller.rev13_scene_camera_target(sample),
            format('EDIT_%s_%s_%03d', safe_template_name(template), stamp, global_index),
            route_group
          )

          is_cut_entry = segment_index > 0 && i == 0
          is_first = global_index == 1
          is_last = segment_index == segments.length - 1 && i == count - 1

          transition =
            if is_cut_entry
              softened_cut
            else
              # Gentle ramp within each individual shot.
              edge = (Math.cos(Math::PI * normalized).abs) ** 4
              base_transition * (1.0 + 0.10 * edge)
            end

          delay =
            if is_first || is_last
              endpoint_pause
            else
              0.0
            end

          rev19_set_page_time(page, transition, delay)

          page.set_attribute(
            'DroneFlightRigAutoCinematic',
            'edit_segment',
            segment_index
          ) if page.respond_to?(:set_attribute)

          page.set_attribute(
            'DroneFlightRigAutoCinematic',
            'soft_cut_entry',
            is_cut_entry
          ) if page.respond_to?(:set_attribute)
        end
      end

      model.commit_operation
      global_index
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # ----------------------------------------------------------------------
    # Rev21 Gallery HTML
    # ----------------------------------------------------------------------
    def gallery_html
      cards = rev19_gallery_cards.map do |card|
        svg =
          if card[:rev19_edit]
            rev19_edit_svg(card[:name])
          else
            gallery_svg(card[:preview])
          end

        {
          name: card[:name],
          category: card[:category],
          desc: card[:desc],
          svg: svg,
          edit: !!card[:rev19_edit]
        }
      end

      cards_json = JSON.generate(cards)
      qualities_json = JSON.generate(QUALITIES)
      framings_json = JSON.generate(FRAMINGS)
      durations_json = JSON.generate(TARGET_DURATIONS_REV21)

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            * { box-sizing: border-box; }
            body {
              margin: 0;
              font-family: "Segoe UI", Arial, sans-serif;
              background: #11151b;
              color: #edf2f7;
              overflow: hidden;
            }
            .top {
              min-height: 94px;
              padding: 14px 18px;
              border-bottom: 1px solid #2a3442;
              background: #161c24;
              display: flex;
              align-items: center;
              justify-content: space-between;
              gap: 16px;
            }
            .title h1 { font-size: 20px; margin: 0 0 4px; }
            .title p { margin: 0; color: #9da9b7; font-size: 12px; }
            .filters { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 8px; }
            select {
              color: #eef4fb; background: #202936; border: 1px solid #394657;
              border-radius: 8px; padding: 9px 28px 9px 10px; min-width: 145px;
            }
            .body {
              height: calc(100vh - 166px); overflow-y: auto; padding: 15px 17px 20px;
            }
            .category {
              margin: 9px 4px 10px; color: #b8c6d5; font-size: 12px;
              font-weight: 750; letter-spacing: .8px;
            }
            .grid {
              display: grid; grid-template-columns: repeat(4, minmax(175px, 1fr));
              gap: 12px; margin-bottom: 20px;
            }
            .card {
              border: 1px solid #2f3a48; border-radius: 12px; background: #181f29;
              overflow: hidden; cursor: pointer; min-height: 212px;
              transition: border-color .12s ease, transform .12s ease, background .12s ease;
              position: relative;
            }
            .card:hover { border-color: #5d7a98; transform: translateY(-1px); background: #1c2531; }
            .card.selected {
              border: 2px solid #53b7ff; box-shadow: 0 0 0 2px rgba(83,183,255,.14);
              background: #1a2835;
            }
            .editBadge {
              position: absolute; right: 8px; top: 8px; z-index: 2;
              border: 1px solid #ff6961; color: #ff8d87; background: rgba(17,21,27,.88);
              border-radius: 999px; font-size: 9px; font-weight: 800; padding: 3px 6px;
            }
            .preview {
              height: 122px; background: radial-gradient(circle at 50% 45%, #263241 0%, #1c2530 58%, #171e27 100%);
              border-bottom: 1px solid #2b3542; padding: 5px 10px;
            }
            .preview svg { width: 100%; height: 100%; }
            .info { padding: 10px 11px 12px; }
            .name { font-size: 13px; font-weight: 650; line-height: 1.25; margin-bottom: 5px; }
            .desc { color: #9eabba; font-size: 11px; line-height: 1.35; }
            .bottom {
              height: 72px; padding: 12px 18px; border-top: 1px solid #2a3442;
              background: #161c24; display: flex; align-items: center;
              justify-content: space-between; gap: 12px;
            }
            .selectedText { font-size: 12px; color: #aeb9c5; min-width: 0; }
            .selectedText strong {
              color: #fff; display: block; font-size: 13px; white-space: nowrap;
              overflow: hidden; text-overflow: ellipsis; max-width: 500px;
            }
            button {
              border: 0; border-radius: 9px; padding: 11px 18px; font-weight: 700; cursor: pointer;
            }
            #cancel { background: #293342; color: #d7dee7; }
            #create { background: #1594e8; color: white; min-width: 150px; }
            #create:disabled { opacity: .45; cursor: default; }
            .actions { display: flex; gap: 8px; }
          </style>
        </head>
        <body>
          <div class="top">
            <div class="title">
              <h1>🎬 Auto Cinematic Rota Galerisi</h1>
              <p>Mavi çizgi gerçek rota karakterini temsil eder. Kırmızı X = yumuşatılmış edit CUT noktası.</p>
            </div>
            <div class="filters">
              <select id="quality" title="Kalite / Scene yoğunluğu"></select>
              <select id="framing" title="Kadraj"></select>
              <select id="duration" title="Hedef video süresi"></select>
            </div>
          </div>

          <div class="body" id="gallery"></div>

          <div class="bottom">
            <div class="selectedText">
              Seçili rota
              <strong id="selectedName">Henüz rota seçilmedi</strong>
            </div>
            <div class="actions">
              <button id="cancel">İptal</button>
              <button id="create" disabled>Bu Rotayı Oluştur</button>
            </div>
          </div>

          <script>
            const cards = #{cards_json};
            const qualities = #{qualities_json};
            const framings = #{framings_json};
            const durations = #{durations_json};

            let selected = null;
            const gallery = document.getElementById('gallery');
            const quality = document.getElementById('quality');
            const framing = document.getElementById('framing');
            const duration = document.getElementById('duration');
            const selectedName = document.getElementById('selectedName');
            const createButton = document.getElementById('create');

            qualities.forEach(v => {
              const o = document.createElement('option');
              o.value = v; o.textContent = 'Kalite: ' + v;
              if (v === 'Sinematik') o.selected = true;
              quality.appendChild(o);
            });

            framings.forEach(v => {
              const o = document.createElement('option');
              o.value = v; o.textContent = 'Kadraj: ' + v;
              if (v === 'Dengeli') o.selected = true;
              framing.appendChild(o);
            });

            durations.forEach(v => {
              const o = document.createElement('option');
              o.value = v; o.textContent = 'Süre: ' + v;
              if (v === '15 sn') o.selected = true;
              duration.appendChild(o);
            });

            const groups = [...new Set(cards.map(c => c.category))];

            groups.forEach(group => {
              const heading = document.createElement('div');
              heading.className = 'category';
              heading.textContent = group;
              gallery.appendChild(heading);

              const grid = document.createElement('div');
              grid.className = 'grid';

              cards.filter(c => c.category === group).forEach(card => {
                const el = document.createElement('div');
                el.className = 'card';
                el.innerHTML = `
                  ${card.edit ? '<div class="editBadge">CUT EDIT</div>' : ''}
                  <div class="preview">${card.svg}</div>
                  <div class="info">
                    <div class="name">${card.name}</div>
                    <div class="desc">${card.desc}</div>
                  </div>
                `;

                el.addEventListener('click', () => {
                  document.querySelectorAll('.card.selected').forEach(x => x.classList.remove('selected'));
                  el.classList.add('selected');
                  selected = card.name;
                  selectedName.textContent = card.name;
                  createButton.disabled = false;
                });

                grid.appendChild(el);
              });

              gallery.appendChild(grid);
            });

            document.getElementById('cancel').addEventListener('click', () => {
              sketchup.auto_cinematic_cancel();
            });

            createButton.addEventListener('click', () => {
              if (!selected) return;
              createButton.disabled = true;
              sketchup.auto_cinematic_select(JSON.stringify({
                template: selected,
                quality: quality.value,
                framing: framing.value,
                duration: duration.value
              }));
            });
          </script>
        </body>
        </html>
      HTML
    end

    # ----------------------------------------------------------------------
    # Override Rev21 gallery opening to accept new templates + duration.
    # ----------------------------------------------------------------------
    def open
      controller = gallery_precheck
      return unless controller

      if defined?(@gallery_dialog) && @gallery_dialog
        begin
          if @gallery_dialog.visible?
            @gallery_dialog.bring_to_front
            return
          end
        rescue StandardError
        end
      end

      @gallery_dialog = UI::HtmlDialog.new(
        dialog_title: 'Auto Cinematic Rota Galerisi',
        preferences_key: 'DroneFlightRigAutoCinematicGalleryRev21',
        scrollable: false,
        resizable: true,
        width: 1040,
        height: 790,
        left: 130,
        top: 80,
        min_width: 780,
        min_height: 580,
        style: UI::HtmlDialog::STYLE_DIALOG
      )

      @gallery_dialog.set_html(gallery_html)

      @gallery_dialog.add_action_callback('auto_cinematic_cancel') do |_context|
        begin
          @gallery_dialog.close if @gallery_dialog
        rescue StandardError
        end
      end

      @gallery_dialog.add_action_callback('auto_cinematic_select') do |_context, payload|
        begin
          data = JSON.parse(payload.to_s)

          template = data['template'].to_s.strip
          quality_name = data['quality'].to_s.strip
          framing_name = data['framing'].to_s.strip
          duration_name = data['duration'].to_s.strip

          unless rev19_all_templates.include?(template)
            UI.messagebox("Geçerli bir sinematik şablon seçilmedi:\n#{template}")
            next
          end

          quality_name = 'Sinematik' unless QUALITIES.include?(quality_name)
          framing_name = 'Dengeli' unless FRAMINGS.include?(framing_name)
          duration_name = '15 sn' unless TARGET_DURATIONS_REV21.include?(duration_name)

          begin
            @gallery_dialog.close if @gallery_dialog
          rescue StandardError
          end

          DroneFlightRig::Guard.defer(0.05) {
            rev19_process_selection(template, quality_name, framing_name, duration_name)
          }
        rescue StandardError => e
          UI.messagebox("Rota galeri seçimi okunamadı:\n\n#{e.message}")
        end
      end

      @gallery_dialog.show
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev21 Gallery] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace
      UI.messagebox("Auto Cinematic galeri penceresi açılamadı:\n\n#{e.message}")
    end

    def rev19_process_selection(template, quality_name, framing_name, duration_name)
      controller = gallery_precheck
      return unless controller

      context = build_context(template)
      return unless context
      context[:framing] = framing_name

      duration_seconds = rev19_target_seconds(duration_name)
      is_edit = rev19_edit_template?(template)

      route_group = nil
      total_length = 0.0
      scene_count = rev19_scene_count_for_duration(duration_seconds, quality_name, edit: is_edit)

      if is_edit
        segments = rev19_edit_segments(template, context)

        if segments.nil? || segments.empty?
          UI.messagebox('Edit rota segmentleri oluşturulamadı.')
          return
        end

        total_length = rev19_total_segment_length(segments)
        route_group = rev19_segmented_route_group(segments, template)
      else
        samples = generate_samples(template, context)

        if samples.nil? || samples.length < 2
          UI.messagebox('Şablon rotası oluşturulamadı.')
          return
        end

        total_length = controller.rev13_route_length(samples)
        route_group = controller.rev13_create_physical_route(samples, total_length)
        route_group.name =
          "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"
      end

      if total_length <= 0.000001
        UI.messagebox('Oluşturulan rota çok kısa.')
        return
      end

      route_group.set_attribute('DroneFlightRigRoute', 'auto_cinematic', true)
      route_group.set_attribute('DroneFlightRigRoute', 'template', template)
      route_group.set_attribute('DroneFlightRigRoute', 'quality', quality_name)
      route_group.set_attribute('DroneFlightRigRoute', 'framing', framing_name)
      route_group.set_attribute('DroneFlightRigRoute', 'target_duration_seconds', duration_seconds)
      route_group.set_attribute('DroneFlightRigRoute', 'planned_scene_count', scene_count)

      route_type_text =
        is_edit ?
          "Edit segmentleri: #{segments.length} (kırmızı X = yumuşatılmış CUT)" :
          'Sürekli tek rota'

      answer =
        UI.messagebox(
          "AUTO CINEMATIC ÖNİZLEME HAZIR\n\n" \
          "Şablon: #{template}\n" \
          "Kalite: #{quality_name}\n" \
          "Kadraj: #{framing_name}\n" \
          "Hedef süre: #{duration_name}\n" \
          "#{route_type_text}\n" \
          "Rota uzunluğu: #{total_length.to_l}\n" \
          "Otomatik Scene: #{scene_count}\n\n" \
          "Fiziksel rota modelde oluşturuldu.\n" \
          "Scene'ler oluşturulsun mu?",
          MB_YESNO
        )

      unless answer == IDYES
        Sketchup.status_text =
          'Auto Cinematic rota önizlemesi bırakıldı; Scene oluşturulmadı.'
        return
      end

      created =
        if is_edit
          rev19_create_edit_scenes(
            controller,
            segments,
            scene_count,
            route_group,
            template,
            quality_name,
            duration_seconds
          )
        else
          rev19_create_continuous_scenes(
            controller,
            samples,
            scene_count,
            route_group,
            template,
            quality_name,
            duration_seconds
          )
        end

      Sketchup.status_text =
        "🎬 Rev23 hazır | #{template} | #{duration_name} | #{created} Scene"

      UI.messagebox(
        "AUTO CINEMATIC TAMAMLANDI\n\n" \
        "#{created} Scene oluşturuldu.\n" \
        "Hedef süre: #{duration_name}\n" \
        "Profil: #{quality_name}\n" \
        "Kadraj: #{framing_name}\n" \
        "#{is_edit ? 'Edit CUT geçişleri yumuşatılmıştır.' : 'Sürekli rota zamanlaması hedef süreye uyarlandı.'}"
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev21] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace
      UI.messagebox("Auto Cinematic sırasında hata oluştu:\n\n#{e.message}")
    end
  end
end


# ============================================================================
# REV21 AUTO CINEMATIC UX + ROUTE CLEARANCE + TRUE HARD CUT
#
# - Every Auto Cinematic route is kept outside the target's central volume.
# - Edit/CUT templates switch instantly between segments (0.0 s transition).
# - 15/30 second selector appears ONLY for "Sosyal Medya" quality.
# - Other qualities use their own speed / scene-density profile with no
#   competing target-duration control.
# - Gallery UI is simplified and requires almost no explanatory text.
# ============================================================================

module DroneFlightRig
  module AutoCinematic
    module_function

    # ----------------------------------------------------------------------
    # Route clearance
    # Prevent every template (continuous and edit) from passing through the
    # target's center / body. The route keeps its original character, but any
    # sample entering the protected horizontal radius is pushed outward.
    # ----------------------------------------------------------------------
    def rev20_clearance_radius(context)
      dims = dimensions(context)

      # Bounding-box based protected core.
      # "Yakın / Dramatik" may approach closer, while "Tam Yapı" keeps the
      # largest safety margin.
      factor =
        case context[:framing].to_s
        when 'Tam Yapı' then 0.64
        when 'Yakın / Dramatik' then 0.42
        else 0.52
        end

      [
        dims[:horizontal] * factor,
        0.75.m.to_f
      ].max
    end

    def rev20_push_sample_outside_center(sample, center, min_radius, fallback_angle = 0.0)
      p = sample[:point]

      dx = p.x - center.x
      dy = p.y - center.y
      horizontal = Math.sqrt(dx * dx + dy * dy)

      return sample if horizontal >= min_radius

      if horizontal <= 0.000001
        dx = Math.cos(fallback_angle)
        dy = Math.sin(fallback_angle)
        horizontal = 1.0
      end

      scale = min_radius / horizontal

      sample = sample.dup
      sample[:point] =
        Geom::Point3d.new(
          center.x + dx * scale,
          center.y + dy * scale,
          p.z
        )

      sample
    end

    def rev20_apply_center_clearance(samples, context)
      return samples unless samples && !samples.empty?

      center = framing_target(context)
      radius = rev20_clearance_radius(context)

      samples.each_with_index.map do |sample, index|
        angle =
          (Math::PI * 2.0 * index.to_f) /
          [samples.length, 1].max

        rev20_push_sample_outside_center(
          sample,
          center,
          radius,
          angle
        )
      end
    end

    def rev20_apply_segment_clearance(segments, context)
      return segments unless segments

      segments.each_with_index.map do |segment, segment_index|
        center = framing_target(context)
        radius = rev20_clearance_radius(context)

        segment.each_with_index.map do |sample, index|
          angle =
            (Math::PI * 2.0 *
             (segment_index + index.to_f / [segment.length, 1].max)) /
            [segments.length, 1].max

          rev20_push_sample_outside_center(
            sample,
            center,
            radius,
            angle
          )
        end
      end
    end

    # ----------------------------------------------------------------------
    # True hard-cut timing
    # ----------------------------------------------------------------------
    def rev20_set_page_time(page, transition, delay)
      if page.respond_to?(:transition_time=)
        begin
          page.transition_time = transition.to_f
        rescue StandardError
        end
      end

      if page.respond_to?(:delay_time=)
        begin
          page.delay_time = [delay.to_f, 0.0].max
        rescue StandardError
        end
      end
    end

    # Social-media edit mode:
    # total target duration is honored, but CUT entries are instantaneous.
    def rev20_create_edit_social_scenes(controller, segments, total_count, route_group,
                                         template, quality_name, duration_seconds)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      stamp = Time.now.strftime('%H%M%S')
      counts = rev19_allocate_segment_counts(segments, total_count)

      endpoint_pause = duration_seconds >= 30.0 ? 0.35 : 0.20

      normal_transition_count =
        counts.inject(0) { |sum, count|
          sum + [count - 1, 0].max
        }

      transition_budget =
        [duration_seconds - endpoint_pause * 2.0, duration_seconds * 0.82].max

      base_transition =
        transition_budget /
        [normal_transition_count, 1].max

      model.start_operation('Rev21 Sosyal Edit Scene Oluştur', true)

      global_index = 0

      segments.each_with_index do |segment, segment_index|
        count = counts[segment_index]
        cumulative = controller.rev13_build_cumulative(segment)
        total = cumulative[-1]

        count.times do |i|
          normalized =
            count <= 1 ?
              0.0 :
              i.to_f / (count - 1).to_f

          sample =
            controller.rev13_interpolated_sample(
              segment,
              cumulative,
              total * normalized
            )

          global_index += 1

          page =
            rev19_add_page(
              model,
              source_camera,
              sample[:point],
              controller.rev13_scene_camera_target(sample),
              format(
                'EDIT_%s_%s_%03d',
                safe_template_name(template),
                stamp,
                global_index
              ),
              route_group
            )

          is_cut_entry =
            segment_index > 0 &&
            i == 0

          is_first =
            global_index == 1

          is_last =
            segment_index == segments.length - 1 &&
            i == count - 1

          transition =
            if is_cut_entry
              0.0
            else
              edge =
                (Math.cos(Math::PI * normalized).abs) ** 4

              base_transition *
              (1.0 + 0.08 * edge)
            end

          delay =
            (is_first || is_last) ?
              endpoint_pause :
              0.0

          rev20_set_page_time(
            page,
            transition,
            delay
          )

          if page.respond_to?(:set_attribute)
            page.set_attribute(
              'DroneFlightRigAutoCinematic',
              'edit_segment',
              segment_index
            )

            page.set_attribute(
              'DroneFlightRigAutoCinematic',
              'hard_cut_entry',
              is_cut_entry
            )
          end
        end
      end

      model.commit_operation
      global_index
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # Non-social edit mode:
    # no target-duration fight. Quality controls scene density and speed.
    def rev20_create_edit_quality_scenes(controller, segments, total_count, route_group,
                                          template, quality_name, quality)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      stamp = Time.now.strftime('%H%M%S')
      counts = rev19_allocate_segment_counts(segments, total_count)

      total_length =
        rev19_total_segment_length(segments)

      total_m =
        total_length /
        1.0.m.to_f

      speed =
        [
          quality[:speed_mps].to_f,
          0.1
        ].max

      travel_seconds =
        total_m /
        speed

      normal_transition_count =
        counts.inject(0) { |sum, count|
          sum + [count - 1, 0].max
        }

      base_transition =
        [
          travel_seconds /
          [normal_transition_count, 1].max,
          0.04
        ].max

      endpoint_pause =
        quality[:endpoint_pause].to_f

      model.start_operation('Rev21 Kalite Edit Scene Oluştur', true)

      global_index = 0

      segments.each_with_index do |segment, segment_index|
        count = counts[segment_index]
        cumulative = controller.rev13_build_cumulative(segment)
        total = cumulative[-1]

        count.times do |i|
          normalized =
            count <= 1 ?
              0.0 :
              i.to_f / (count - 1).to_f

          sample =
            controller.rev13_interpolated_sample(
              segment,
              cumulative,
              total * normalized
            )

          global_index += 1

          page =
            rev19_add_page(
              model,
              source_camera,
              sample[:point],
              controller.rev13_scene_camera_target(sample),
              format(
                'EDIT_%s_%s_%03d',
                safe_template_name(template),
                stamp,
                global_index
              ),
              route_group
            )

          is_cut_entry =
            segment_index > 0 &&
            i == 0

          is_first =
            global_index == 1

          is_last =
            segment_index == segments.length - 1 &&
            i == count - 1

          transition =
            if is_cut_entry
              0.0
            else
              edge =
                (Math.cos(Math::PI * normalized).abs) ** 4

              base_transition *
              (1.0 + quality[:edge_slow].to_f * 0.12 * edge)
            end

          delay =
            (is_first || is_last) ?
              endpoint_pause :
              0.0

          rev20_set_page_time(
            page,
            transition,
            delay
          )
        end
      end

      model.commit_operation
      global_index
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # Continuous Social Media:
    # only Social Media mode receives a requested total time.
    def rev20_create_social_continuous_scenes(controller, samples, scene_count,
                                               route_group, template,
                                               duration_seconds)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      cumulative = controller.rev13_build_cumulative(samples)
      total = cumulative[-1]
      stamp = Time.now.strftime('%H%M%S')

      endpoint_pause =
        duration_seconds >= 30.0 ?
          0.30 :
          0.18

      transition_budget =
        [duration_seconds - endpoint_pause * 2.0, duration_seconds * 0.84].max

      base_transition =
        transition_budget /
        [scene_count - 1, 1].max

      model.start_operation('Rev21 Sosyal Auto Cinematic', true)

      scene_count.times do |index|
        normalized =
          scene_count <= 1 ?
            0.0 :
            index.to_f /
            (scene_count - 1).to_f

        sample =
          controller.rev13_interpolated_sample(
            samples,
            cumulative,
            total * normalized
          )

        page =
          rev19_add_page(
            model,
            source_camera,
            sample[:point],
            controller.rev13_scene_camera_target(sample),
            format(
              'AUTO_%s_%s_%03d',
              safe_template_name(template),
              stamp,
              index + 1
            ),
            route_group
          )

        edge =
          (Math.cos(Math::PI * normalized).abs) ** 5

        transition =
          base_transition *
          (1.0 + 0.07 * edge)

        delay =
          (index == 0 || index == scene_count - 1) ?
            endpoint_pause :
            0.0

        rev20_set_page_time(
          page,
          transition,
          delay
        )
      end

      model.commit_operation
      scene_count
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # ----------------------------------------------------------------------
    # Minimal gallery
    # ----------------------------------------------------------------------
    def gallery_html
      cards =
        rev19_gallery_cards.map do |card|
          svg =
            if card[:rev19_edit]
              rev19_edit_svg(card[:name])
            else
              gallery_svg(card[:preview])
            end

          {
            name: card[:name],
            category: card[:category],
            desc: card[:desc],
            svg: svg,
            edit: !!card[:rev19_edit]
          }
        end

      cards_json = JSON.generate(cards)
      qualities_json = JSON.generate(QUALITIES)
      framings_json = JSON.generate(FRAMINGS)
      durations_json = JSON.generate(TARGET_DURATIONS_REV21)

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            * { box-sizing: border-box; }
            body {
              margin: 0;
              font-family: "Segoe UI", Arial, sans-serif;
              background: #11151b;
              color: #edf2f7;
              overflow: hidden;
            }
            .top {
              min-height: 78px;
              padding: 13px 18px;
              border-bottom: 1px solid #2a3442;
              background: #161c24;
              display: flex;
              align-items: center;
              justify-content: space-between;
              gap: 14px;
            }
            h1 {
              margin: 0;
              font-size: 19px;
              font-weight: 650;
            }
            .filters {
              display: flex;
              flex-wrap: wrap;
              gap: 8px;
              justify-content: flex-end;
            }
            select {
              color: #eef4fb;
              background: #202936;
              border: 1px solid #394657;
              border-radius: 8px;
              padding: 9px 28px 9px 10px;
              min-width: 145px;
              outline: none;
            }
            #durationWrap.hidden {
              display: none;
            }
            .body {
              height: calc(100vh - 150px);
              overflow-y: auto;
              padding: 15px 17px 20px;
            }
            .category {
              margin: 9px 4px 10px;
              color: #b8c6d5;
              font-size: 12px;
              font-weight: 750;
              letter-spacing: .8px;
            }
            .grid {
              display: grid;
              grid-template-columns: repeat(4, minmax(175px, 1fr));
              gap: 12px;
              margin-bottom: 20px;
            }
            .card {
              border: 1px solid #2f3a48;
              border-radius: 12px;
              background: #181f29;
              overflow: hidden;
              cursor: pointer;
              min-height: 205px;
              transition: border-color .12s ease, transform .12s ease, background .12s ease;
              position: relative;
            }
            .card:hover {
              border-color: #5d7a98;
              transform: translateY(-1px);
              background: #1c2531;
            }
            .card.selected {
              border: 2px solid #53b7ff;
              box-shadow: 0 0 0 2px rgba(83,183,255,.14);
              background: #1a2835;
            }
            .editBadge {
              position: absolute;
              right: 8px;
              top: 8px;
              z-index: 2;
              border: 1px solid #ff6961;
              color: #ff8d87;
              background: rgba(17,21,27,.90);
              border-radius: 999px;
              font-size: 9px;
              font-weight: 800;
              padding: 3px 6px;
            }
            .preview {
              height: 120px;
              background: radial-gradient(circle at 50% 45%, #263241 0%, #1c2530 58%, #171e27 100%);
              border-bottom: 1px solid #2b3542;
              padding: 5px 10px;
            }
            .preview svg { width: 100%; height: 100%; }
            .info { padding: 10px 11px 12px; }
            .name {
              font-size: 13px;
              font-weight: 650;
              line-height: 1.25;
              margin-bottom: 4px;
            }
            .desc {
              color: #9eabba;
              font-size: 11px;
              line-height: 1.32;
            }
            .bottom {
              height: 72px;
              padding: 12px 18px;
              border-top: 1px solid #2a3442;
              background: #161c24;
              display: flex;
              align-items: center;
              justify-content: space-between;
              gap: 12px;
            }
            .selectedText {
              font-size: 11px;
              color: #8f9baa;
              min-width: 0;
            }
            .selectedText strong {
              color: #fff;
              display: block;
              font-size: 13px;
              white-space: nowrap;
              overflow: hidden;
              text-overflow: ellipsis;
              max-width: 510px;
            }
            button {
              border: 0;
              border-radius: 9px;
              padding: 11px 18px;
              font-weight: 700;
              cursor: pointer;
            }
            #cancel { background: #293342; color: #d7dee7; }
            #create { background: #1594e8; color: white; min-width: 140px; }
            #create:disabled { opacity: .45; cursor: default; }
            .actions { display: flex; gap: 8px; }
          </style>
        </head>
        <body>
          <div class="top">
            <h1>🎬 Auto Cinematic</h1>

            <div class="filters">
              <select id="quality"></select>
              <select id="framing"></select>
              <span id="durationWrap" class="hidden">
                <select id="duration"></select>
              </span>
            </div>
          </div>

          <div class="body" id="gallery"></div>

          <div class="bottom">
            <div class="selectedText">
              Seçili rota
              <strong id="selectedName">Bir rota seç</strong>
            </div>

            <div class="actions">
              <button id="cancel">İptal</button>
              <button id="create" disabled>Oluştur</button>
            </div>
          </div>

          <script>
            const cards = #{cards_json};
            const qualities = #{qualities_json};
            const framings = #{framings_json};
            const durations = #{durations_json};

            let selected = null;

            const gallery = document.getElementById('gallery');
            const quality = document.getElementById('quality');
            const framing = document.getElementById('framing');
            const duration = document.getElementById('duration');
            const durationWrap = document.getElementById('durationWrap');
            const selectedName = document.getElementById('selectedName');
            const createButton = document.getElementById('create');

            qualities.forEach(v => {
              const o = document.createElement('option');
              o.value = v;
              o.textContent = v;
              if (v === 'Sinematik') o.selected = true;
              quality.appendChild(o);
            });

            framings.forEach(v => {
              const o = document.createElement('option');
              o.value = v;
              o.textContent = v;
              if (v === 'Dengeli') o.selected = true;
              framing.appendChild(o);
            });

            durations.forEach(v => {
              const o = document.createElement('option');
              o.value = v;
              o.textContent = v;
              if (v === '15 sn') o.selected = true;
              duration.appendChild(o);
            });

            function updateDurationVisibility() {
              const social = quality.value === 'Sosyal Medya';
              durationWrap.classList.toggle('hidden', !social);
            }

            quality.addEventListener('change', updateDurationVisibility);
            updateDurationVisibility();

            const groups = [...new Set(cards.map(c => c.category))];

            groups.forEach(group => {
              const heading = document.createElement('div');
              heading.className = 'category';
              heading.textContent = group;
              gallery.appendChild(heading);

              const grid = document.createElement('div');
              grid.className = 'grid';

              cards.filter(c => c.category === group).forEach(card => {
                const el = document.createElement('div');
                el.className = 'card';

                el.innerHTML = `
                  ${card.edit ? '<div class="editBadge">CUT</div>' : ''}
                  <div class="preview">${card.svg}</div>
                  <div class="info">
                    <div class="name">${card.name}</div>
                    <div class="desc">${card.desc}</div>
                  </div>
                `;

                el.addEventListener('click', () => {
                  document.querySelectorAll('.card.selected')
                    .forEach(x => x.classList.remove('selected'));

                  el.classList.add('selected');
                  selected = card.name;
                  selectedName.textContent = card.name;
                  createButton.disabled = false;
                });

                grid.appendChild(el);
              });

              gallery.appendChild(grid);
            });

            document.getElementById('cancel')
              .addEventListener('click', () => {
                sketchup.auto_cinematic_cancel();
              });

            createButton.addEventListener('click', () => {
              if (!selected) return;

              createButton.disabled = true;

              sketchup.auto_cinematic_select(JSON.stringify({
                template: selected,
                quality: quality.value,
                framing: framing.value,
                duration:
                  quality.value === 'Sosyal Medya' ?
                    duration.value :
                    ''
              }));
            });
          </script>
        </body>
        </html>
      HTML
    end

    # ----------------------------------------------------------------------
    # Rev21 selection callback.
    # ----------------------------------------------------------------------
    def open
      controller = gallery_precheck
      return unless controller

      if defined?(@gallery_dialog) && @gallery_dialog
        begin
          if @gallery_dialog.visible?
            @gallery_dialog.bring_to_front
            return
          end
        rescue StandardError
        end
      end

      @gallery_dialog =
        UI::HtmlDialog.new(
          dialog_title: 'Auto Cinematic',
          preferences_key: 'DroneFlightRigAutoCinematicGalleryRev21',
          scrollable: false,
          resizable: true,
          width: 1040,
          height: 790,
          left: 130,
          top: 80,
          min_width: 780,
          min_height: 580,
          style: UI::HtmlDialog::STYLE_DIALOG
        )

      @gallery_dialog.set_html(
        gallery_html
      )

      @gallery_dialog.add_action_callback(
        'auto_cinematic_cancel'
      ) do |_context|
        begin
          @gallery_dialog.close if @gallery_dialog
        rescue StandardError
        end
      end

      @gallery_dialog.add_action_callback(
        'auto_cinematic_select'
      ) do |_context, payload|
        begin
          data =
            JSON.parse(
              payload.to_s
            )

          template =
            data['template'].to_s.strip

          quality_name =
            data['quality'].to_s.strip

          framing_name =
            data['framing'].to_s.strip

          duration_name =
            data['duration'].to_s.strip

          unless rev19_all_templates.include?(template)
            UI.messagebox(
              "Geçerli bir rota seçilmedi."
            )
            next
          end

          quality_name =
            'Sinematik' unless
            QUALITIES.include?(
              quality_name
            )

          framing_name =
            'Dengeli' unless
            FRAMINGS.include?(
              framing_name
            )

          if quality_name == 'Sosyal Medya'
            duration_name =
              '15 sn' unless
              TARGET_DURATIONS_REV21.include?(
                duration_name
              )
          else
            duration_name = ''
          end

          begin
            @gallery_dialog.close if @gallery_dialog
          rescue StandardError
          end

          DroneFlightRig::Guard.defer(0.05) {
            rev20_process_selection(
              template,
              quality_name,
              framing_name,
              duration_name
            )
          }
        rescue StandardError => e
          UI.messagebox(
            "Seçim okunamadı:\n\n#{e.message}"
          )
        end
      end

      @gallery_dialog.show
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev21 Gallery] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Auto Cinematic açılamadı:\n\n#{e.message}"
      )
    end

    # ----------------------------------------------------------------------
    # Final Rev21 pipeline.
    # ----------------------------------------------------------------------
    def rev20_process_selection(template, quality_name, framing_name, duration_name)
      controller = gallery_precheck
      return unless controller

      context = build_context(template)
      return unless context

      context[:framing] =
        framing_name

      quality =
        QUALITY[quality_name] ||
        QUALITY['Sinematik']

      is_social =
        quality_name ==
        'Sosyal Medya'

      is_edit =
        rev19_edit_template?(
          template
        )

      route_group = nil
      total_length = 0.0
      scene_count = 0
      duration_seconds = nil

      if is_edit
        segments =
          rev19_edit_segments(
            template,
            context
          )

        segments =
          rev20_apply_segment_clearance(
            segments,
            context
          )

        if segments.nil? ||
           segments.empty?
          UI.messagebox(
            'Rota oluşturulamadı.'
          )
          return
        end

        total_length =
          rev19_total_segment_length(
            segments
          )

        route_group =
          rev19_segmented_route_group(
            segments,
            template
          )

        if is_social
          duration_seconds =
            rev19_target_seconds(
              duration_name
            )

          scene_count =
            rev19_scene_count_for_duration(
              duration_seconds,
              quality_name,
              edit: true
            )
        else
          # No target-duration control: quality + route length decides scenes.
          scene_count =
            automatic_scene_count(
              template,
              total_length,
              quality
            )
        end
      else
        samples =
          generate_samples(
            template,
            context
          )

        samples =
          rev20_apply_center_clearance(
            samples,
            context
          )

        if samples.nil? ||
           samples.length < 2
          UI.messagebox(
            'Rota oluşturulamadı.'
          )
          return
        end

        total_length =
          controller.rev13_route_length(
            samples
          )

        route_group =
          controller.rev13_create_physical_route(
            samples,
            total_length
          )

        route_group.name =
          "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"

        if is_social
          duration_seconds =
            rev19_target_seconds(
              duration_name
            )

          scene_count =
            rev19_scene_count_for_duration(
              duration_seconds,
              quality_name,
              edit: false
            )
        else
          scene_count =
            automatic_scene_count(
              template,
              total_length,
              quality
            )
        end
      end

      if total_length <= 0.000001
        UI.messagebox(
          'Rota çok kısa.'
        )
        return
      end

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'auto_cinematic',
        true
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'template',
        template
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'quality',
        quality_name
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'framing',
        framing_name
      )

      route_group.set_attribute(
        'DroneFlightRigRoute',
        'planned_scene_count',
        scene_count
      )

      if is_social
        route_group.set_attribute(
          'DroneFlightRigRoute',
          'target_duration_seconds',
          duration_seconds
        )
      end

      summary =
        [
          template,
          quality_name,
          framing_name
        ]

      summary <<
        duration_name if
        is_social

      answer =
        UI.messagebox(
          "#{summary.join('  •  ')}\n\n" \
          "#{scene_count} Scene oluşturulsun mu?",
          MB_YESNO
        )

      unless answer == IDYES
        Sketchup.status_text =
          'Rota önizlemesi bırakıldı.'
        return
      end

      created =
        if is_edit
          if is_social
            rev20_create_edit_social_scenes(
              controller,
              segments,
              scene_count,
              route_group,
              template,
              quality_name,
              duration_seconds
            )
          else
            rev20_create_edit_quality_scenes(
              controller,
              segments,
              scene_count,
              route_group,
              template,
              quality_name,
              quality
            )
          end
        else
          if is_social
            rev20_create_social_continuous_scenes(
              controller,
              samples,
              scene_count,
              route_group,
              template,
              duration_seconds
            )
          else
            create_scenes(
              controller,
              samples,
              scene_count,
              route_group,
              template,
              quality_name,
              quality
            )
          end
        end

      Sketchup.status_text =
        "🎬 #{template} | #{created} Scene"

      UI.messagebox(
        "#{created} Scene hazır."
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev21] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Auto Cinematic hatası:\n\n#{e.message}"
      )
    end
  end
end


# ============================================================================
# REV21 SINGLE-SOURCE ROUTE ENGINE
#
# The gallery and SketchUp route now use the SAME finalized point arrays.
# There is no separate hand-drawn preview geometry anymore.
#
# Center avoidance is calculated against the focus target bounding volume in
# the active route basis. If a curve enters the protected footprint it is
# routed around one side of that footprint instead of being radially pushed
# point-by-point (which could create a chord through the center).
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    module_function

    def rev21_basis_bounds(context)
      dims = dimensions(context)
      center = framing_target(context)
      basis = route_basis(context, dims)
      bb = context[:bounds]

      min = bb.min
      max = bb.max

      corners = [
        [min.x, min.y, min.z], [max.x, min.y, min.z],
        [min.x, max.y, min.z], [max.x, max.y, min.z],
        [min.x, min.y, max.z], [max.x, min.y, max.z],
        [min.x, max.y, max.z], [max.x, max.y, max.z]
      ]

      max_forward = 0.0
      max_right = 0.0

      corners.each do |xyz|
        dx = xyz[0] - center.x
        dy = xyz[1] - center.y

        forward = dx * basis[:fx] + dy * basis[:fy]
        right   = dx * basis[:rx] + dy * basis[:ry]

        max_forward = [max_forward, forward.abs].max
        max_right   = [max_right, right.abs].max
      end

      margin_factor =
        case context[:framing].to_s
        when 'Tam Yapı' then 1.34
        when 'Yakın / Dramatik' then 1.10
        else 1.20
        end

      {
        center: center,
        basis: basis,
        forward_radius: [max_forward * margin_factor, 0.65.m.to_f].max,
        right_radius:   [max_right   * margin_factor, 0.65.m.to_f].max
      }
    end

    def rev21_local_xy(point, data)
      center = data[:center]
      basis = data[:basis]

      dx = point.x - center.x
      dy = point.y - center.y

      [
        dx * basis[:fx] + dy * basis[:fy],
        dx * basis[:rx] + dy * basis[:ry]
      ]
    end

    def rev21_world_xy(original_point, forward, right, data)
      center = data[:center]
      basis = data[:basis]

      Geom::Point3d.new(
        center.x + basis[:fx] * forward + basis[:rx] * right,
        center.y + basis[:fy] * forward + basis[:ry] * right,
        original_point.z
      )
    end

    def rev21_choose_detour_side(samples, data, fallback_side)
      weighted = 0.0

      samples.each do |sample|
        forward, right = rev21_local_xy(sample[:point], data)
        rf = data[:forward_radius]
        rr = data[:right_radius]

        inside =
          (forward / rf) ** 2 +
          (right / rr) ** 2 < 1.0

        weighted += right if inside
      end

      return 1.0 if weighted > 0.000001
      return -1.0 if weighted < -0.000001

      fallback_side >= 0 ? 1.0 : -1.0
    end

    def rev21_avoid_target_footprint(samples, context, fallback_side = 1)
      return samples unless samples && samples.length > 1

      data = rev21_basis_bounds(context)
      rf = data[:forward_radius]
      rr = data[:right_radius]
      side = rev21_choose_detour_side(samples, data, fallback_side)

      # Small extra clearance so line interpolation between neighboring points
      # cannot graze the target boundary.
      rr_safe = rr * 1.05

      samples.each_with_index.map do |sample, index|
        forward, right = rev21_local_xy(sample[:point], data)

        normalized =
          (forward / rf) ** 2 +
          (right / rr) ** 2

        next sample if normalized >= 1.0

        clamped_forward = [[forward, -rf * 0.999].max, rf * 0.999].min

        boundary_right =
          rr_safe *
          Math.sqrt(
            [1.0 - (clamped_forward / rf) ** 2, 0.0].max
          )

        # Keep all points inside one continuous forbidden-zone crossing on the
        # same side. This produces a genuine bypass arc rather than a chord
        # through the model center.
        new_right = side * [boundary_right, rr_safe * 0.18].max

        adjusted = sample.dup
        adjusted[:point] =
          rev21_world_xy(
            sample[:point],
            clamped_forward,
            new_right,
            data
          )

        adjusted
      end
    end

    # Single authoritative route generation path.
    def rev21_final_route_data(template, context)
      if rev19_edit_template?(template)
        raw_segments = rev19_edit_segments(template, context)
        return nil unless raw_segments && !raw_segments.empty?

        segments =
          raw_segments.each_with_index.map do |segment, index|
            rev21_avoid_target_footprint(
              segment,
              context,
              index.even? ? 1 : -1
            )
          end

        {
          edit: true,
          segments: segments,
          samples: nil
        }
      else
        raw_samples = generate_samples(template, context)
        return nil unless raw_samples && raw_samples.length > 1

        samples =
          rev21_avoid_target_footprint(
            raw_samples,
            context,
            1
          )

        {
          edit: false,
          segments: nil,
          samples: samples
        }
      end
    end

    # ----------------------------------------------------------------------
    # Gallery preview from the actual finalized route.
    # ----------------------------------------------------------------------
    def rev21_project_route_point(point, context)
      data = rev21_basis_bounds(context)
      forward, right = rev21_local_xy(point, data)
      center = data[:center]

      z_scale = [dimensions(context)[:height], 0.75.m.to_f].max
      z = (point.z - center.z) / z_scale

      # Isometric-ish projection: still readable for top-view curves while
      # preserving vertical rise/spiral information.
      [
        right + forward * 0.22,
        -forward * 0.62 - z * data[:right_radius] * 0.58
      ]
    end

    def rev21_preview_svg(template, context)
      route = rev21_final_route_data(template, context)
      return gallery_svg('straight') unless route

      groups = route[:edit] ? route[:segments] : [route[:samples]]

      projected =
        groups.map do |samples|
          samples.map { |sample| rev21_project_route_point(sample[:point], context) }
        end

      all_points = projected.flatten(1)
      return gallery_svg('straight') if all_points.empty?

      xs = all_points.map(&:first)
      ys = all_points.map(&:last)

      min_x, max_x = xs.minmax
      min_y, max_y = ys.minmax

      width  = [max_x - min_x, 0.001].max
      height = [max_y - min_y, 0.001].max

      scale = [126.0 / width, 82.0 / height].min
      ox = 80.0 - (min_x + max_x) * 0.5 * scale
      oy = 61.0 - (min_y + max_y) * 0.5 * scale

      paths =
        projected.map.with_index do |points, segment_index|
          d =
            points.map.with_index do |(x, y), index|
              px = ox + x * scale
              py = oy + y * scale
              "#{index == 0 ? 'M' : 'L'}#{format('%.1f', px)} #{format('%.1f', py)}"
            end.join(' ')

          %Q{<path d="#{d}" fill="none" stroke="#55b7ff" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/>}
        end.join

      cuts = ''
      if route[:edit] && projected.length > 1
        projected[1..-1].each do |points|
          next if points.empty?
          x, y = points.first
          px = ox + x * scale
          py = oy + y * scale

          cuts << %Q{
            <circle cx="#{format('%.1f', px)}" cy="#{format('%.1f', py)}"
                    r="7" fill="#11151b" stroke="#ff6961" stroke-width="3"/>
            <path d="M#{format('%.1f', px-4)} #{format('%.1f', py-4)}
                     L#{format('%.1f', px+4)} #{format('%.1f', py+4)}
                     M#{format('%.1f', px+4)} #{format('%.1f', py-4)}
                     L#{format('%.1f', px-4)} #{format('%.1f', py+4)}"
                  stroke="#ff6961" stroke-width="2"/>
          }
        end
      end

      # Target footprint is deliberately schematic. The blue route itself is
      # the exact finalized route projected from the same samples later used
      # to create SketchUp geometry.
      %Q{
        <svg viewBox="0 0 160 120" aria-hidden="true">
          <rect x="50" y="37" width="60" height="46" rx="7"
                fill="#232a35" stroke="#697586" stroke-width="2"/>
          <circle cx="80" cy="60" r="4.5" fill="#f5b642"/>
          #{paths}
          #{cuts}
        </svg>
      }
    rescue StandardError => e
      puts "[Drone][Rev21 Preview] #{template}: #{e.class}: #{e.message}"
      gallery_svg('straight')
    end

    def rev21_gallery_cards_with_svg
      context = build_context('Odak - 360 Orbit')
      return [] unless context

      # Gallery previews use the default balanced framing. Actual size may
      # change with the user's framing choice, but topology/curve character is
      # generated by exactly the same route engine.
      context = context.dup
      context[:framing] = 'Dengeli'

      rev19_gallery_cards.map do |card|
        {
          name: card[:name],
          category: card[:category],
          desc: card[:desc],
          svg: rev21_preview_svg(card[:name], context),
          edit: !!card[:rev19_edit]
        }
      end
    end

    # ----------------------------------------------------------------------
    # Minimal Rev21 gallery using exact route previews.
    # ----------------------------------------------------------------------
    def gallery_html
      cards_json = JSON.generate(rev21_gallery_cards_with_svg)
      qualities_json = JSON.generate(QUALITIES)
      framings_json = JSON.generate(FRAMINGS)
      durations_json = JSON.generate(TARGET_DURATIONS_REV21)

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            *{box-sizing:border-box} body{margin:0;font-family:"Segoe UI",Arial,sans-serif;background:#11151b;color:#edf2f7;overflow:hidden}
            .top{min-height:78px;padding:13px 18px;border-bottom:1px solid #2a3442;background:#161c24;display:flex;align-items:center;justify-content:space-between;gap:14px}
            h1{margin:0;font-size:19px;font-weight:650}.filters{display:flex;flex-wrap:wrap;gap:8px;justify-content:flex-end}
            select{color:#eef4fb;background:#202936;border:1px solid #394657;border-radius:8px;padding:9px 28px 9px 10px;min-width:145px;outline:none}
            #durationWrap.hidden{display:none}.body{height:calc(100vh - 150px);overflow-y:auto;padding:15px 17px 20px}
            .category{margin:9px 4px 10px;color:#b8c6d5;font-size:12px;font-weight:750;letter-spacing:.8px}
            .grid{display:grid;grid-template-columns:repeat(4,minmax(175px,1fr));gap:12px;margin-bottom:20px}
            .card{border:1px solid #2f3a48;border-radius:12px;background:#181f29;overflow:hidden;cursor:pointer;min-height:205px;transition:.12s;position:relative}
            .card:hover{border-color:#5d7a98;transform:translateY(-1px);background:#1c2531}.card.selected{border:2px solid #53b7ff;box-shadow:0 0 0 2px rgba(83,183,255,.14);background:#1a2835}
            .editBadge{position:absolute;right:8px;top:8px;z-index:2;border:1px solid #ff6961;color:#ff8d87;background:rgba(17,21,27,.90);border-radius:999px;font-size:9px;font-weight:800;padding:3px 6px}
            .preview{height:120px;background:radial-gradient(circle at 50% 45%,#263241 0%,#1c2530 58%,#171e27 100%);border-bottom:1px solid #2b3542;padding:5px 10px}.preview svg{width:100%;height:100%}
            .info{padding:10px 11px 12px}.name{font-size:13px;font-weight:650;line-height:1.25;margin-bottom:4px}.desc{color:#9eabba;font-size:11px;line-height:1.32}
            .bottom{height:72px;padding:12px 18px;border-top:1px solid #2a3442;background:#161c24;display:flex;align-items:center;justify-content:space-between;gap:12px}
            .selectedText{font-size:11px;color:#8f9baa;min-width:0}.selectedText strong{color:#fff;display:block;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:510px}
            button{border:0;border-radius:9px;padding:11px 18px;font-weight:700;cursor:pointer}#cancel{background:#293342;color:#d7dee7}#create{background:#1594e8;color:white;min-width:140px}#create:disabled{opacity:.45;cursor:default}.actions{display:flex;gap:8px}
          </style>
        </head>
        <body>
          <div class="top"><h1>🎬 Auto Cinematic</h1><div class="filters"><select id="quality"></select><select id="framing"></select><span id="durationWrap" class="hidden"><select id="duration"></select></span></div></div>
          <div class="body" id="gallery"></div>
          <div class="bottom"><div class="selectedText">Seçili rota<strong id="selectedName">Bir rota seç</strong></div><div class="actions"><button id="cancel">İptal</button><button id="create" disabled>Oluştur</button></div></div>
          <script>
            const cards=#{cards_json},qualities=#{qualities_json},framings=#{framings_json},durations=#{durations_json};let selected=null;
            const gallery=document.getElementById('gallery'),quality=document.getElementById('quality'),framing=document.getElementById('framing'),duration=document.getElementById('duration'),durationWrap=document.getElementById('durationWrap'),selectedName=document.getElementById('selectedName'),createButton=document.getElementById('create');
            qualities.forEach(v=>{const o=document.createElement('option');o.value=v;o.textContent=v;if(v==='Sinematik')o.selected=true;quality.appendChild(o)});
            framings.forEach(v=>{const o=document.createElement('option');o.value=v;o.textContent=v;if(v==='Dengeli')o.selected=true;framing.appendChild(o)});
            durations.forEach(v=>{const o=document.createElement('option');o.value=v;o.textContent=v;if(v==='15 sn')o.selected=true;duration.appendChild(o)});
            function updateDuration(){durationWrap.classList.toggle('hidden',quality.value!=='Sosyal Medya')} quality.addEventListener('change',updateDuration);updateDuration();
            [...new Set(cards.map(c=>c.category))].forEach(group=>{const h=document.createElement('div');h.className='category';h.textContent=group;gallery.appendChild(h);const grid=document.createElement('div');grid.className='grid';cards.filter(c=>c.category===group).forEach(card=>{const el=document.createElement('div');el.className='card';el.innerHTML=`${card.edit?'<div class="editBadge">CUT</div>':''}<div class="preview">${card.svg}</div><div class="info"><div class="name">${card.name}</div><div class="desc">${card.desc}</div></div>`;el.addEventListener('click',()=>{document.querySelectorAll('.card.selected').forEach(x=>x.classList.remove('selected'));el.classList.add('selected');selected=card.name;selectedName.textContent=card.name;createButton.disabled=false});grid.appendChild(el)});gallery.appendChild(grid)});
            document.getElementById('cancel').addEventListener('click',()=>sketchup.auto_cinematic_cancel());
            createButton.addEventListener('click',()=>{if(!selected)return;createButton.disabled=true;sketchup.auto_cinematic_select(JSON.stringify({template:selected,quality:quality.value,framing:framing.value,duration:quality.value==='Sosyal Medya'?duration.value:''}))});
          </script>
        </body>
        </html>
      HTML
    end

    # ----------------------------------------------------------------------
    # Final Rev21 generation pipeline: uses the SAME final route data as the
    # preview generator above.
    # ----------------------------------------------------------------------
    def rev20_process_selection(template, quality_name, framing_name, duration_name)
      controller = gallery_precheck
      return unless controller

      context = build_context(template)
      return unless context
      context[:framing] = framing_name

      quality = QUALITY[quality_name] || QUALITY['Sinematik']
      is_social = quality_name == 'Sosyal Medya'

      route = rev21_final_route_data(template, context)
      unless route
        UI.messagebox('Rota oluşturulamadı.')
        return
      end

      is_edit = route[:edit]
      route_group = nil
      total_length = 0.0
      scene_count = 0
      duration_seconds = nil

      if is_edit
        segments = route[:segments]
        total_length = rev19_total_segment_length(segments)
        route_group = rev19_segmented_route_group(segments, template)

        if is_social
          duration_seconds = rev19_target_seconds(duration_name)
          scene_count = rev19_scene_count_for_duration(duration_seconds, quality_name, edit: true)
        else
          scene_count = automatic_scene_count(template, total_length, quality)
        end
      else
        samples = route[:samples]
        total_length = controller.rev13_route_length(samples)
        route_group = controller.rev13_create_physical_route(samples, total_length)
        route_group.name = "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"

        if is_social
          duration_seconds = rev19_target_seconds(duration_name)
          scene_count = rev19_scene_count_for_duration(duration_seconds, quality_name, edit: false)
        else
          scene_count = automatic_scene_count(template, total_length, quality)
        end
      end

      if total_length <= 0.000001
        UI.messagebox('Rota çok kısa.')
        return
      end

      route_group.set_attribute('DroneFlightRigRoute','auto_cinematic',true)
      route_group.set_attribute('DroneFlightRigRoute','template',template)
      route_group.set_attribute('DroneFlightRigRoute','quality',quality_name)
      route_group.set_attribute('DroneFlightRigRoute','framing',framing_name)
      route_group.set_attribute('DroneFlightRigRoute','planned_scene_count',scene_count)
      route_group.set_attribute('DroneFlightRigRoute','route_engine','REV21_SINGLE_SOURCE')
      route_group.set_attribute('DroneFlightRigRoute','target_duration_seconds',duration_seconds) if is_social

      summary = [template, quality_name, framing_name]
      summary << duration_name if is_social

      answer = UI.messagebox("#{summary.join('  •  ')}\n\n#{scene_count} Scene oluşturulsun mu?", MB_YESNO)
      unless answer == IDYES
        Sketchup.status_text = 'Rota önizlemesi bırakıldı.'
        return
      end

      created =
        if is_edit
          if is_social
            rev20_create_edit_social_scenes(controller,segments,scene_count,route_group,template,quality_name,duration_seconds)
          else
            rev20_create_edit_quality_scenes(controller,segments,scene_count,route_group,template,quality_name,quality)
          end
        else
          if is_social
            rev20_create_social_continuous_scenes(controller,samples,scene_count,route_group,template,duration_seconds)
          else
            create_scenes(controller,samples,scene_count,route_group,template,quality_name,quality)
          end
        end

      Sketchup.status_text = "🎬 #{template} | #{created} Scene"
      UI.messagebox("#{created} Scene hazır.")
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev21] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace
      UI.messagebox("Auto Cinematic hatası:\n\n#{e.message}")
    end
  end
end


# ============================================================================
# REV23 - CLEAN CINEMATIC ROUTES + AUTOMATIC MANUAL ROUTE TIMING
#
# Design goals:
# - No extra "route visibility" toolbar button.
# - Route guide geometry stays available while editing, but every generated
#   Scene stores ALL Drone FPV route guides as hidden.
# - Manual route recording no longer asks for Scene count. Scene density and
#   transition timing are calculated automatically from path length, altitude
#   variation, camera direction change and curvature.
# - Auto Cinematic gallery is reduced to 14 clear templates:
#       8 architectural continuous routes
#       6 social-media edit/CUT routes
# - Architectural routes introduce elevation and façade coverage instead of
#   defaulting to full 360-degree orbiting.
# - Social-media routes use only 2-3 clean shot segments.
# - CUT transitions are intentionally short and softened (0.10 s), not zero.
# - Gallery preview has exactly ONE start marker and ONE final marker.
#   CUT positions are shown only as small amber separators.
# - Gallery preview and real route geometry continue to use the same finalized
#   route samples (single-source route engine).
# ============================================================================

module DroneFlightRig
  ROUTE_TAG_NAME_REV23 = 'OmniFly - Rotalar' unless const_defined?(:ROUTE_TAG_NAME_REV23)

  def self.route_tag_rev23
    model = Sketchup.active_model
    return nil unless model

    tag = model.layers[ROUTE_TAG_NAME_REV23]
    tag ||= model.layers.add(ROUTE_TAG_NAME_REV23)
    tag
  rescue StandardError => e
    puts "[Drone][Rev23 Tag] #{e.class}: #{e.message}"
    nil
  end

  def self.assign_route_tag_rev23(entity)
    return entity unless entity && entity.valid?

    tag = route_tag_rev23
    entity.layer = tag if tag
    entity
  rescue StandardError
    entity
  end

  def self.route_groups_rev23(model = Sketchup.active_model)
    return [] unless model

    groups = []

    # Current code creates top-level route groups. Keep the search intentionally
    # light so Scene creation remains cheap even in heavy models.
    model.entities.grep(Sketchup::Group).each do |group|
      next unless group.valid?

      dict = 'DroneFlightRigRoute'
      is_route =
        !group.get_attribute(dict, 'recorded_at').nil? ||
        group.get_attribute(dict, 'auto_cinematic', false) == true ||
        !group.get_attribute(dict, 'template').nil?

      groups << group if is_route
    end

    groups
  rescue StandardError
    []
  end

  def self.hide_all_routes_in_page_rev23(page, model = Sketchup.active_model)
    return page unless page

    begin
      tag = route_tag_rev23

      # Prefer Tag visibility if the current SketchUp build exposes it.
      if tag && page.respond_to?(:set_visibility)
        begin
          page.set_visibility(tag, false)
        rescue StandardError
        end
      end

      # Also store explicit group visibility. This is the compatibility path
      # and guarantees that older route groups do not leak into the animation.
      if page.respond_to?(:set_drawingelement_visibility)
        begin
          page.use_hidden_objects = true if page.respond_to?(:use_hidden_objects=)
        rescue StandardError
        end

        route_groups_rev23(model).each do |group|
          begin
            page.set_drawingelement_visibility(group, false)
          rescue StandardError
          end
        end
      end
    rescue StandardError => e
      puts "[Drone][Rev23 Scene Route Hide] #{e.class}: #{e.message}"
    end

    page
  end
end


# ============================================================================
# MANUAL ROUTE: AUTOMATIC SCENE DENSITY + AUTOMATIC TIMING
# ============================================================================
module DroneFlightRig
  class FlightController
    # Keep one alias to the Rev21 physical-route creator.
    unless method_defined?(:rev23_original_create_physical_route)
      alias_method :rev23_original_create_physical_route, :rev13_create_physical_route
    end

    def rev13_create_physical_route(samples, total_length)
      group = rev23_original_create_physical_route(samples, total_length)
      DroneFlightRig.assign_route_tag_rev23(group)
      group
    end

    def rev23_angle_delta_deg(a, b)
      d = (b.to_f - a.to_f).abs % 360.0
      d > 180.0 ? 360.0 - d : d
    end

    def rev23_manual_route_metrics(samples)
      total_length = rev13_route_length(samples)
      total_m = total_length / 1.0.m.to_f

      yaw_change = 0.0
      pitch_change = 0.0
      elevation_m = 0.0
      bend_deg = 0.0

      previous_move = nil

      samples.each_cons(2) do |a, b|
        yaw_change += rev23_angle_delta_deg(a[:yaw], b[:yaw])
        pitch_change += (b[:pitch].to_f - a[:pitch].to_f).abs
        elevation_m += (b[:point].z - a[:point].z).abs / 1.0.m.to_f

        move = b[:point] - a[:point]

        if move.length > 0.000001
          if previous_move && previous_move.length > 0.000001
            begin
              angle = previous_move.angle_between(move) * 180.0 / Math::PI
              bend_deg += angle.abs
            rescue StandardError
            end
          end

          previous_move = move
        end
      end

      {
        total_length: total_length,
        total_m: total_m,
        yaw_change: yaw_change,
        pitch_change: pitch_change,
        elevation_m: elevation_m,
        bend_deg: bend_deg
      }
    end

    # Scene density is deliberately based on motion complexity, not only path
    # length. A straight run stays economical; turns / climbs gain extra keys.
    def rev23_automatic_manual_scene_count(samples)
      m = rev23_manual_route_metrics(samples)

      score =
        10.0 +
        m[:total_m] / 1.10 +
        m[:yaw_change] / 18.0 +
        m[:pitch_change] / 13.0 +
        m[:bend_deg] / 24.0 +
        m[:elevation_m] / 1.10

      [
        [score.round, 14].max,
        [ROUTE_MAX_SCENES, 90].min
      ].min
    end

    # Create weighted positions along the recorded route. Higher curvature,
    # camera rotation and vertical movement receive more Scene density.
    def rev23_manual_weight_map(samples)
      distance_cumulative = [0.0]
      weight_cumulative = [0.0]

      previous_move = nil

      samples.each_cons(2) do |a, b|
        segment = a[:point].distance(b[:point])
        segment_m = segment / 1.0.m.to_f

        yaw = rev23_angle_delta_deg(a[:yaw], b[:yaw])
        pitch = (b[:pitch].to_f - a[:pitch].to_f).abs
        vertical_m = (b[:point].z - a[:point].z).abs / 1.0.m.to_f

        move = b[:point] - a[:point]
        bend = 0.0

        if move.length > 0.000001 && previous_move && previous_move.length > 0.000001
          begin
            bend = previous_move.angle_between(move) * 180.0 / Math::PI
          rescue StandardError
            bend = 0.0
          end
        end

        previous_move = move if move.length > 0.000001

        # Distance remains the dominant term. Motion changes add local density.
        weight =
          [segment_m / 0.90, 0.02].max +
          yaw / 11.0 +
          pitch / 9.0 +
          vertical_m / 0.55 +
          bend / 14.0

        distance_cumulative << distance_cumulative[-1] + segment
        weight_cumulative << weight_cumulative[-1] + weight
      end

      [distance_cumulative, weight_cumulative]
    end

    def rev23_distance_for_weight(distance_cumulative, weight_cumulative, target_weight)
      return 0.0 if target_weight <= 0.0
      return distance_cumulative[-1] if target_weight >= weight_cumulative[-1]

      hi = weight_cumulative.bsearch_index { |value| value >= target_weight }
      hi ||= weight_cumulative.length - 1
      lo = [hi - 1, 0].max

      w0 = weight_cumulative[lo]
      w1 = weight_cumulative[hi]
      d0 = distance_cumulative[lo]
      d1 = distance_cumulative[hi]

      if (w1 - w0).abs <= 0.000001
        d0
      else
        t = (target_weight - w0) / (w1 - w0)
        d0 + (d1 - d0) * t
      end
    end

    def rev23_manual_scene_distances(samples, count)
      distance_cumulative, weight_cumulative = rev23_manual_weight_map(samples)
      total_weight = weight_cumulative[-1]

      return [0.0, distance_cumulative[-1]] if count <= 2 || total_weight <= 0.000001

      count.times.map do |index|
        fraction = index.to_f / (count - 1).to_f
        rev23_distance_for_weight(
          distance_cumulative,
          weight_cumulative,
          total_weight * fraction
        )
      end
    end

    def rev23_set_manual_page_time(page, transition, delay)
      if page.respond_to?(:transition_time=)
        begin
          page.transition_time = [transition.to_f, 0.10].max
        rescue StandardError
        end
      end

      if page.respond_to?(:delay_time=)
        begin
          page.delay_time = [delay.to_f, 0.0].max
        rescue StandardError
        end
      end
    end

    # Fully automatic manual-route Scene creator.
    def rev23_create_manual_route_scenes(samples, route_group, view = nil)
      model = Sketchup.active_model
      pages = model.pages
      scene_count = rev23_automatic_manual_scene_count(samples)
      path_cumulative = rev13_build_cumulative(samples)
      distances = rev23_manual_scene_distances(samples, scene_count)

      source_camera =
        view ?
          view.camera :
          model.active_view.camera

      source_fov = source_camera.perspective? ? source_camera.fov : 35.0
      source_aspect = source_camera.aspect_ratio
      stamp = Time.now.strftime('%H%M%S')

      # Intentionally calm master speed. The exported video can safely be
      # accelerated later without having to repair stuttering source motion.
      master_speed_mps = 3.10

      model.start_operation('Rev23 Otomatik FPV Rota Scene Oluştur', true)

      created = 0
      previous_sample = nil

      distances.each_with_index do |distance, index|
        sample =
          rev13_interpolated_sample(
            samples,
            path_cumulative,
            distance
          )

        page =
          pages.add(
            format('FPV_Rota_%s_%03d', stamp, index + 1),
            PAGE_USE_CAMERA
          )

        page.use_camera = true

        camera = page.camera
        camera.perspective = true
        camera.set(
          sample[:point],
          rev13_scene_camera_target(sample),
          Geom::Vector3d.new(0.0, 0.0, 1.0)
        )
        camera.fov = source_fov
        camera.aspect_ratio = source_aspect

        transition =
          if previous_sample
            distance_m =
              previous_sample[:point].distance(sample[:point]) /
              1.0.m.to_f

            yaw_delta =
              rev23_angle_delta_deg(
                previous_sample[:yaw],
                sample[:yaw]
              )

            pitch_delta =
              (
                sample[:pitch].to_f -
                previous_sample[:pitch].to_f
              ).abs

            # Camera changes slow very slightly so interpolation stays clean.
            motion_factor =
              1.0 +
              [yaw_delta / 90.0, 0.22].min +
              [pitch_delta / 70.0, 0.14].min

            [
              distance_m / master_speed_mps * motion_factor,
              0.11
            ].max
          else
            0.18
          end

        normalized =
          scene_count <= 1 ?
            0.0 :
            index.to_f / (scene_count - 1).to_f

        # A small ease at the two ends, no long pauses.
        edge =
          (Math.cos(Math::PI * normalized).abs) ** 4

        transition *= 1.0 + 0.14 * edge

        delay =
          if index == 0 || index == scene_count - 1
            0.12
          else
            0.0
          end

        rev23_set_manual_page_time(page, transition, delay)
        DroneFlightRig.hide_all_routes_in_page_rev23(page, model)

        if page.respond_to?(:set_attribute)
          page.set_attribute('DroneFlightRigRoute', 'manual_auto_timed', true)
          page.set_attribute('DroneFlightRigRoute', 'route_scene_index', index)
        end

        previous_sample = sample
        created += 1
      end

      model.commit_operation
      created
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # Override the old "ask Scene count" workflow.
    def rev13_finish_route_recording(view = nil)
      rev13_route_init
      return unless @route_recording

      rev13_capture_route_sample(true)
      @route_recording = false

      samples = rev13_compact_route_samples(@route_samples)

      if samples.length < 2
        UI.messagebox(
          "Rota oluşturulamadı.\n\nKayıt sırasında yeterli kamera hareketi bulunamadı."
        )
        @route_samples.clear
        return
      end

      total_length = rev13_route_length(samples)

      if total_length < ROUTE_MIN_TOTAL_LENGTH
        UI.messagebox(
          "Rota çok kısa.\n\nOtomatik Scene oluşturmak için biraz daha uzun bir hareket kaydet."
        )
        @route_samples.clear
        return
      end

      route_group = rev13_create_physical_route(samples, total_length)
      @last_route_group = route_group

      scene_count = rev23_automatic_manual_scene_count(samples)
      created = rev23_create_manual_route_scenes(samples, route_group, view)

      # REV34: manual recordings feed the same smooth-preview engine used by
      # Auto Cinematic. The physical route and V-Ray Scenes remain untouched.
      DroneFlightRig::SmoothRoutePreview.set(samples) if defined?(DroneFlightRig::SmoothRoutePreview)

      @route_samples.clear

      Sketchup.status_text =
        "✅ Manuel rota hazır | #{created} Scene otomatik zamanlandı | #{total_length.to_l}"
    rescue StandardError => e
      @route_recording = false
      @route_samples.clear if @route_samples

      puts "[Drone][Rev23 Manuel Rota] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace

      UI.messagebox(
        "Manuel rota otomatik işlenirken hata oluştu:\n\n#{e.message}"
      )
    end
  end
end


# ============================================================================
# AUTO CINEMATIC - 14 CLEAN ROUTES
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    module_function

    REV23_ARCH_TEMPLATES = [
      'Mimari - Yükselen Cephe',
      'Mimari - Alçaktan Yükseğe',
      'Mimari - Çapraz Yükseliş',
      'Mimari - Yanal Cephe',
      'Mimari - 160° Kısmi Yay',
      'Mimari - Üstten Alçalan Reveal',
      'Mimari - Girişten Çatıya',
      'Mimari - İki Cephe Geçişi'
    ].freeze

    REV23_SOCIAL_TEMPLATES = [
      'Sosyal - Genişten Hero CUT',
      'Sosyal - Alt Cephe + Üst Detay',
      'Sosyal - Köşe + Yükseliş',
      'Sosyal - Giriş + Cephe + Final',
      'Sosyal - Yan Geçiş + Hero',
      'Sosyal - Düşük + Orta + Yüksek'
    ].freeze

    REV23_GALLERY_CARDS = [
      {
        name: 'Mimari - Yükselen Cephe',
        category: 'MİMARİ',
        desc: 'Cephe boyunca ilerlerken irtifa kazanır; bakış yüksekliği de yükselir.',
        social: false
      },
      {
        name: 'Mimari - Alçaktan Yükseğe',
        category: 'MİMARİ',
        desc: 'Alt kotta başlar, yapıyı kademeli biçimde yukarıdan tanıtır.',
        social: false
      },
      {
        name: 'Mimari - Çapraz Yükseliş',
        category: 'MİMARİ',
        desc: 'Tek cephede kalmadan çapraz ilerler ve kontrollü yükselir.',
        social: false
      },
      {
        name: 'Mimari - Yanal Cephe',
        category: 'MİMARİ',
        desc: 'Cepheyi bir uçtan diğerine sade ve okunaklı biçimde tarar.',
        social: false
      },
      {
        name: 'Mimari - 160° Kısmi Yay',
        category: 'MİMARİ',
        desc: 'Tam orbit yapmadan iki-üç cepheyi yükselen kısmi yayla gösterir.',
        social: false
      },
      {
        name: 'Mimari - Üstten Alçalan Reveal',
        category: 'MİMARİ',
        desc: 'Yüksek kotta başlar, doğal bakışla aşağı doğru yapıyı açar.',
        social: false
      },
      {
        name: 'Mimari - Girişten Çatıya',
        category: 'MİMARİ',
        desc: 'Giriş kotundan başlayıp çatı seviyesine kontrollü yükselir.',
        social: false
      },
      {
        name: 'Mimari - İki Cephe Geçişi',
        category: 'MİMARİ',
        desc: 'Bir köşeyi kullanarak iki cepheyi tek sakin hareketle tanıtır.',
        social: false
      },
      {
        name: 'Sosyal - Genişten Hero CUT',
        category: 'SOSYAL MEDYA',
        desc: 'Geniş tanıtım, kısa CUT, güçlü hero final.',
        social: true
      },
      {
        name: 'Sosyal - Alt Cephe + Üst Detay',
        category: 'SOSYAL MEDYA',
        desc: 'Alt cephe planından üst kot detayına iki temiz çekim.',
        social: true
      },
      {
        name: 'Sosyal - Köşe + Yükseliş',
        category: 'SOSYAL MEDYA',
        desc: 'Köşe geçişi ve yüksek kot reveal; iki parçalı edit.',
        social: true
      },
      {
        name: 'Sosyal - Giriş + Cephe + Final',
        category: 'SOSYAL MEDYA',
        desc: 'Giriş, ana cephe ve yüksek finalden oluşan üç kısa plan.',
        social: true
      },
      {
        name: 'Sosyal - Yan Geçiş + Hero',
        category: 'SOSYAL MEDYA',
        desc: 'Yanal hareketten hero kadraja yumuşak CUT ile geçer.',
        social: true
      },
      {
        name: 'Sosyal - Düşük + Orta + Yüksek',
        category: 'SOSYAL MEDYA',
        desc: 'Üç irtifa seviyesinden yapıyı hızlı ama anlaşılır tanıtır.',
        social: true
      }
    ].freeze

    # Replace legacy template list used by selection validation.
    remove_const(:TEMPLATES) if const_defined?(:TEMPLATES, false)
    TEMPLATES = (REV23_ARCH_TEMPLATES + REV23_SOCIAL_TEMPLATES).freeze

    REV23_CUT_SECONDS = 0.10

    def rev23_clamp(value, minimum, maximum)
      [[value, minimum].max, maximum].min
    end

    def rev23_bezier_value(a, b, c, d, t)
      u = 1.0 - t
      u*u*u*a + 3.0*u*u*t*b + 3.0*u*t*t*c + t*t*t*d
    end

    def rev23_bezier_local(points, t)
      [
        rev23_bezier_value(points[0][0], points[1][0], points[2][0], points[3][0], t),
        rev23_bezier_value(points[0][1], points[1][1], points[2][1], points[3][1], t),
        rev23_bezier_value(points[0][2], points[1][2], points[2][2], points[3][2], t)
      ]
    end

    def rev23_world_local(center, basis, dims, local)
      horizontal = [dims[:horizontal], 1.0.m.to_f].max
      vertical = [dims[:height], 1.0.m.to_f].max

      offset_point(
        center,
        basis,
        local[0] * horizontal,
        local[1] * horizontal,
        local[2] * vertical
      )
    end

    def rev23_look_point(style, eye, local, center, basis, dims)
      horizontal = [dims[:horizontal], 1.0.m.to_f].max
      height = [dims[:height], 1.0.m.to_f].max

      case style
      when :level
        # Nearly horizontal architectural look. It follows the current height
        # instead of forcing the camera to stare at the building's Z center.
        Geom::Point3d.new(
          eye.x + basis[:fx] * horizontal * 0.80,
          eye.y + basis[:fy] * horizontal * 0.80,
          eye.z - height * 0.015
        )
      when :facade_band
        band =
          rev23_clamp(
            local[2] * 0.72,
            -0.34,
            0.44
          )

        offset_point(
          center,
          basis,
          0.02 * horizontal,
          local[1] * horizontal * 0.12,
          band * height
        )
      when :high_band
        band =
          rev23_clamp(
            local[2] * 0.55 + 0.12,
            -0.18,
            0.52
          )

        offset_point(
          center,
          basis,
          0.0,
          local[1] * horizontal * 0.08,
          band * height
        )
      else
        framing_target(
          {
            center: center,
            focus_point: center,
            bounds: Geom::BoundingBox.new,
            framing: 'Dengeli'
          }
        ) rescue center
      end
    end

    def rev23_curve_samples(context, control_points, look_style, count = 91)
      dims = dimensions(context)
      center = framing_target(context)
      basis = route_basis(context, dims)
      samples = []

      count.times do |i|
        t = count <= 1 ? 0.0 : i.to_f / (count - 1).to_f
        local = rev23_bezier_local(control_points, t)
        eye = rev23_world_local(center, basis, dims, local)
        look = rev23_look_point(look_style, eye, local, center, basis, dims)
        samples << look_sample(eye, look)
      end

      samples
    end

    def rev23_arc_samples(context, start_deg, end_deg, radius_scale,
                          z0, z1, look_style, count = 111)
      dims = dimensions(context)
      center = framing_target(context)
      base_angle = current_angle_around(center, context[:camera])
      radius =
        [
          dims[:horizontal] * radius_scale,
          dims[:height] * 1.05,
          2.0.m.to_f
        ].max

      samples = []

      count.times do |i|
        t = count <= 1 ? 0.0 : i.to_f / (count - 1).to_f
        angle =
          base_angle +
          (start_deg + (end_deg - start_deg) * t) *
          Math::PI / 180.0

        z_local = z0 + (z1 - z0) * t

        eye =
          point_on_orbit(
            center,
            radius,
            angle,
            center.z + dims[:height] * z_local
          )

        # Local surrogate used by height-following look calculation.
        local = [0.0, 0.0, z_local]
        look = rev23_look_point(look_style, eye, local, center, route_basis(context, dims), dims)
        samples << look_sample(eye, look)
      end

      samples
    end

    def rev23_arch_route(template, context)
      case template
      when 'Mimari - Yükselen Cephe'
        rev23_curve_samples(
          context,
          [
            [-1.55, -0.78, -0.32],
            [-1.38, -0.54, -0.08],
            [-1.18,  0.20,  0.34],
            [-1.02,  0.72,  0.76]
          ],
          :facade_band
        )
      when 'Mimari - Alçaktan Yükseğe'
        rev23_curve_samples(
          context,
          [
            [-1.72,  0.72, -0.42],
            [-1.48,  0.58, -0.20],
            [-1.14,  0.18,  0.48],
            [-0.98, -0.42,  0.98]
          ],
          :level
        )
      when 'Mimari - Çapraz Yükseliş'
        rev23_curve_samples(
          context,
          [
            [-1.35, -1.10, -0.24],
            [-0.82, -1.16,  0.02],
            [ 0.20, -1.08,  0.40],
            [ 0.78, -0.92,  0.72]
          ],
          :facade_band
        )
      when 'Mimari - Yanal Cephe'
        rev23_curve_samples(
          context,
          [
            [-1.04, -1.45, -0.05],
            [-1.02, -0.72,  0.00],
            [-1.00,  0.72,  0.16],
            [-0.98,  1.45,  0.28]
          ],
          :facade_band
        )
      when 'Mimari - 160° Kısmi Yay'
        rev23_arc_samples(
          context,
          -80.0,
          80.0,
          1.08,
          -0.10,
          0.48,
          :facade_band
        )
      when 'Mimari - Üstten Alçalan Reveal'
        rev23_curve_samples(
          context,
          [
            [-1.08,  0.92,  1.12],
            [-1.16,  0.72,  0.90],
            [-1.34,  0.30,  0.42],
            [-1.52, -0.20,  0.02]
          ],
          :level
        )
      when 'Mimari - Girişten Çatıya'
        rev23_curve_samples(
          context,
          [
            [-1.82, -0.14, -0.38],
            [-1.54, -0.08, -0.12],
            [-1.15,  0.10,  0.46],
            [-0.94,  0.30,  0.94]
          ],
          :facade_band
        )
      when 'Mimari - İki Cephe Geçişi'
        rev23_arc_samples(
          context,
          -58.0,
          48.0,
          1.10,
          -0.02,
          0.34,
          :facade_band,
          91
        )
      else
        nil
      end
    end

    # Social routes intentionally use only 2-3 clearly separated shots.
    # Each shot itself is a simple cubic route.
    def rev23_social_segments(template, context)
      definitions =
        case template
        when 'Sosyal - Genişten Hero CUT'
          [
            [
              [-1.75, -0.90, -0.12],
              [-1.55, -0.82, -0.04],
              [-1.28, -0.70,  0.10],
              [-1.08, -0.58,  0.18]
            ],
            [
              [-1.06,  0.82,  0.18],
              [-1.02,  0.58,  0.24],
              [-0.98,  0.28,  0.34],
              [-0.94,  0.02,  0.42]
            ]
          ]
        when 'Sosyal - Alt Cephe + Üst Detay'
          [
            [
              [-1.38, -0.92, -0.34],
              [-1.28, -0.52, -0.26],
              [-1.14, -0.08, -0.16],
              [-1.04,  0.30, -0.06]
            ],
            [
              [-1.20,  0.76,  0.62],
              [-1.12,  0.56,  0.70],
              [-1.04,  0.26,  0.82],
              [-0.98, -0.10,  0.90]
            ]
          ]
        when 'Sosyal - Köşe + Yükseliş'
          [
            [
              [-1.18, -1.12, -0.18],
              [-0.96, -1.16, -0.10],
              [-0.64, -1.14,  0.04],
              [-0.38, -1.08,  0.16]
            ],
            [
              [-0.12,  1.10,  0.06],
              [-0.42,  1.08,  0.24],
              [-0.72,  1.02,  0.52],
              [-0.98,  0.90,  0.78]
            ]
          ]
        when 'Sosyal - Giriş + Cephe + Final'
          [
            [
              [-1.78, -0.18, -0.34],
              [-1.58, -0.12, -0.26],
              [-1.34, -0.04, -0.12],
              [-1.14,  0.08,  0.00]
            ],
            [
              [-1.02, -1.00,  0.08],
              [-1.00, -0.54,  0.10],
              [-0.98,  0.16,  0.18],
              [-0.98,  0.84,  0.26]
            ],
            [
              [-1.18,  0.62,  0.72],
              [-1.12,  0.38,  0.78],
              [-1.04,  0.10,  0.84],
              [-0.98, -0.16,  0.88]
            ]
          ]
        when 'Sosyal - Yan Geçiş + Hero'
          [
            [
              [-1.04, -1.34,  0.02],
              [-1.02, -0.90,  0.06],
              [-1.00, -0.38,  0.12],
              [-0.98,  0.08,  0.18]
            ],
            [
              [-1.30,  0.72,  0.34],
              [-1.20,  0.54,  0.38],
              [-1.08,  0.28,  0.42],
              [-0.98,  0.02,  0.46]
            ]
          ]
        when 'Sosyal - Düşük + Orta + Yüksek'
          [
            [
              [-1.32, -0.82, -0.34],
              [-1.22, -0.52, -0.30],
              [-1.12, -0.20, -0.24],
              [-1.04,  0.10, -0.18]
            ],
            [
              [-1.05,  0.86,  0.10],
              [-1.02,  0.54,  0.14],
              [-1.00,  0.18,  0.20],
              [-0.98, -0.16,  0.26]
            ],
            [
              [-1.18, -0.66,  0.68],
              [-1.10, -0.44,  0.74],
              [-1.02, -0.18,  0.82],
              [-0.96,  0.10,  0.90]
            ]
          ]
        else
          nil
        end

      return nil unless definitions

      styles =
        case template
        when 'Sosyal - Alt Cephe + Üst Detay'
          [:facade_band, :high_band]
        when 'Sosyal - Köşe + Yükseliş'
          [:facade_band, :level]
        when 'Sosyal - Düşük + Orta + Yüksek'
          [:facade_band, :facade_band, :level]
        else
          Array.new(definitions.length, :facade_band)
        end

      definitions.each_with_index.map do |points, index|
        rev23_curve_samples(
          context,
          points,
          styles[index],
          51
        ).each_with_index.map do |sample, sample_index|
          sample[:rev23_segment] = index
          sample[:rev23_cut_before] = index > 0 && sample_index == 0
          sample
        end
      end
    end

    # This replaces the Rev21 final route pipeline. Preview and actual creation
    # both call this exact function.
    def rev21_final_route_data(template, context)
      if REV23_SOCIAL_TEMPLATES.include?(template)
        segments = rev23_social_segments(template, context)
        return nil unless segments

        safe_segments =
          segments.each_with_index.map do |segment, index|
            rev21_avoid_target_footprint(
              segment,
              context,
              index.even? ? 1.0 : -1.0
            )
          end

        {
          edit: true,
          segments: safe_segments
        }
      elsif REV23_ARCH_TEMPLATES.include?(template)
        samples = rev23_arch_route(template, context)
        return nil unless samples

        {
          edit: false,
          samples: rev21_avoid_target_footprint(samples, context, 1.0)
        }
      else
        nil
      end
    end

    # Dedicated gallery cards - no legacy route catalogue.
    def rev21_gallery_cards_with_svg
      context = build_context(REV23_ARCH_TEMPLATES.first)
      return [] unless context

      context = context.dup
      context[:framing] = 'Dengeli'

      REV23_GALLERY_CARDS.map do |card|
        {
          name: card[:name],
          category: card[:category],
          desc: card[:desc],
          svg: rev21_preview_svg(card[:name], context),
          edit: card[:social]
        }
      end
    end

    # Simple preview: one START, one FINAL. CUT points are separators, not
    # extra endpoints. Geometry is projected from the actual final route.
    def rev21_preview_svg(template, context)
      route = rev21_final_route_data(template, context)
      return gallery_svg('straight') unless route

      groups = route[:edit] ? route[:segments] : [route[:samples]]

      projected =
        groups.map do |samples|
          samples.map do |sample|
            rev21_project_route_point(sample[:point], context)
          end
        end

      all_points = projected.flatten(1)
      return gallery_svg('straight') if all_points.empty?

      xs = all_points.map(&:first)
      ys = all_points.map(&:last)
      min_x, max_x = xs.minmax
      min_y, max_y = ys.minmax

      width = [max_x - min_x, 0.001].max
      height = [max_y - min_y, 0.001].max
      scale = [124.0 / width, 78.0 / height].min

      ox = 80.0 - (min_x + max_x) * 0.5 * scale
      oy = 60.0 - (min_y + max_y) * 0.5 * scale

      svg_paths =
        projected.map do |points|
          d =
            points.map.with_index do |(x, y), index|
              px = ox + x * scale
              py = oy + y * scale
              "#{index == 0 ? 'M' : 'L'}#{format('%.1f', px)} #{format('%.1f', py)}"
            end.join(' ')

          %Q{<path d="#{d}" fill="none" stroke="#55b7ff" stroke-width="4.5" stroke-linecap="round" stroke-linejoin="round"/>}
        end.join

      first_x, first_y = projected.first.first
      last_x, last_y = projected.last.last
      start_px = ox + first_x * scale
      start_py = oy + first_y * scale
      final_px = ox + last_x * scale
      final_py = oy + last_y * scale

      cut_marks = ''

      if route[:edit] && projected.length > 1
        projected[1..-1].each do |points|
          next if points.empty?

          x, y = points.first
          px = ox + x * scale
          py = oy + y * scale

          cut_marks << %Q{
            <circle cx="#{format('%.1f', px)}" cy="#{format('%.1f', py)}"
                    r="4.5" fill="#11151b" stroke="#f5b642" stroke-width="2"/>
            <path d="M#{format('%.1f', px-2.5)} #{format('%.1f', py+4)}
                     L#{format('%.1f', px+2.5)} #{format('%.1f', py-4)}"
                  stroke="#f5b642" stroke-width="2.2" stroke-linecap="round"/>
          }
        end
      end

      %Q{
        <svg viewBox="0 0 160 120" aria-hidden="true">
          <rect x="52" y="38" width="56" height="44" rx="5"
                fill="#232a35" stroke="#697586" stroke-width="2"/>
          #{svg_paths}
          #{cut_marks}
          <circle cx="#{format('%.1f', start_px)}" cy="#{format('%.1f', start_py)}"
                  r="5.2" fill="#65d17a" stroke="#11151b" stroke-width="1.5"/>
          <circle cx="#{format('%.1f', final_px)}" cy="#{format('%.1f', final_py)}"
                  r="5.2" fill="#ff6961" stroke="#11151b" stroke-width="1.5"/>
        </svg>
      }
    rescue StandardError => e
      puts "[Drone][Rev23 Preview] #{template}: #{e.class}: #{e.message}"
      gallery_svg('straight')
    end

    # Clean gallery. Quality selects the route family:
    # - Social Media => only the 6 CUT templates + 15/30s selector
    # - Other qualities => only the 8 continuous architectural templates
    def gallery_html
      cards_json = JSON.generate(rev21_gallery_cards_with_svg)
      qualities_json = JSON.generate(QUALITIES)
      framings_json = JSON.generate(FRAMINGS)
      durations_json = JSON.generate(TARGET_DURATIONS_REV21)

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <style>
            *{box-sizing:border-box}
            body{margin:0;font-family:"Segoe UI",Arial,sans-serif;background:#11151b;color:#edf2f7;overflow:hidden}
            .top{min-height:78px;padding:13px 18px;border-bottom:1px solid #2a3442;background:#161c24;display:flex;align-items:center;justify-content:space-between;gap:14px}
            h1{margin:0;font-size:19px;font-weight:650}
            .filters{display:flex;flex-wrap:wrap;gap:8px;justify-content:flex-end}
            select{color:#eef4fb;background:#202936;border:1px solid #394657;border-radius:8px;padding:9px 28px 9px 10px;min-width:145px;outline:none}
            #durationWrap.hidden{display:none}
            .body{height:calc(100vh - 150px);overflow-y:auto;padding:15px 17px 20px}
            .category{margin:8px 4px 10px;color:#b8c6d5;font-size:12px;font-weight:750;letter-spacing:.8px}
            .grid{display:grid;grid-template-columns:repeat(4,minmax(175px,1fr));gap:12px;margin-bottom:18px}
            .card{border:1px solid #2f3a48;border-radius:12px;background:#181f29;overflow:hidden;cursor:pointer;min-height:205px;transition:.12s;position:relative}
            .card:hover{border-color:#5d7a98;transform:translateY(-1px);background:#1c2531}
            .card.selected{border:2px solid #53b7ff;box-shadow:0 0 0 2px rgba(83,183,255,.14);background:#1a2835}
            .editBadge{position:absolute;right:8px;top:8px;z-index:2;border:1px solid #f5b642;color:#ffd37a;background:rgba(17,21,27,.92);border-radius:999px;font-size:9px;font-weight:800;padding:3px 6px}
            .preview{height:120px;background:radial-gradient(circle at 50% 45%,#263241 0%,#1c2530 58%,#171e27 100%);border-bottom:1px solid #2b3542;padding:5px 10px}
            .preview svg{width:100%;height:100%}
            .info{padding:10px 11px 12px}
            .name{font-size:13px;font-weight:650;line-height:1.25;margin-bottom:4px}
            .desc{color:#9eabba;font-size:11px;line-height:1.32}
            .bottom{height:72px;padding:12px 18px;border-top:1px solid #2a3442;background:#161c24;display:flex;align-items:center;justify-content:space-between;gap:12px}
            .selectedText{font-size:11px;color:#8f9baa;min-width:0}
            .selectedText strong{color:#fff;display:block;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:510px}
            button{border:0;border-radius:9px;padding:11px 18px;font-weight:700;cursor:pointer}
            #cancel{background:#293342;color:#d7dee7}
            #create{background:#1594e8;color:white;min-width:140px}
            #create:disabled{opacity:.45;cursor:default}
            .actions{display:flex;gap:8px}
          </style>
        </head>
        <body>
          <div class="top">
            <h1>🎬 Auto Cinematic</h1>
            <div class="filters">
              <select id="quality"></select>
              <select id="framing"></select>
              <span id="durationWrap" class="hidden"><select id="duration"></select></span>
            </div>
          </div>

          <div class="body" id="gallery"></div>

          <div class="bottom">
            <div class="selectedText">Seçili rota<strong id="selectedName">Bir rota seç</strong></div>
            <div class="actions">
              <button id="cancel">İptal</button>
              <button id="create" disabled>Oluştur</button>
            </div>
          </div>

          <script>
            const cards=#{cards_json};
            const qualities=#{qualities_json};
            const framings=#{framings_json};
            const durations=#{durations_json};

            let selected=null;

            const gallery=document.getElementById('gallery');
            const quality=document.getElementById('quality');
            const framing=document.getElementById('framing');
            const duration=document.getElementById('duration');
            const durationWrap=document.getElementById('durationWrap');
            const selectedName=document.getElementById('selectedName');
            const createButton=document.getElementById('create');

            qualities.forEach(v=>{
              const o=document.createElement('option');
              o.value=v;o.textContent=v;
              if(v==='Sinematik')o.selected=true;
              quality.appendChild(o);
            });

            framings.forEach(v=>{
              const o=document.createElement('option');
              o.value=v;o.textContent=v;
              if(v==='Dengeli')o.selected=true;
              framing.appendChild(o);
            });

            durations.forEach(v=>{
              const o=document.createElement('option');
              o.value=v;o.textContent=v;
              if(v==='15 sn')o.selected=true;
              duration.appendChild(o);
            });

            function render(){
              const social=quality.value==='Sosyal Medya';
              durationWrap.classList.toggle('hidden',!social);
              gallery.innerHTML='';
              selected=null;
              selectedName.textContent='Bir rota seç';
              createButton.disabled=true;

              const visible=cards.filter(c=>social?c.edit:!c.edit);
              const groups=[...new Set(visible.map(c=>c.category))];

              groups.forEach(group=>{
                const h=document.createElement('div');
                h.className='category';
                h.textContent=group;
                gallery.appendChild(h);

                const grid=document.createElement('div');
                grid.className='grid';

                visible.filter(c=>c.category===group).forEach(card=>{
                  const el=document.createElement('div');
                  el.className='card';
                  el.innerHTML=`${card.edit?'<div class="editBadge">CUT</div>':''}<div class="preview">${card.svg}</div><div class="info"><div class="name">${card.name}</div><div class="desc">${card.desc}</div></div>`;

                  el.addEventListener('click',()=>{
                    document.querySelectorAll('.card.selected').forEach(x=>x.classList.remove('selected'));
                    el.classList.add('selected');
                    selected=card.name;
                    selectedName.textContent=card.name;
                    createButton.disabled=false;
                  });

                  grid.appendChild(el);
                });

                gallery.appendChild(grid);
              });
            }

            quality.addEventListener('change',render);
            render();

            document.getElementById('cancel').addEventListener('click',()=>sketchup.auto_cinematic_cancel());

            createButton.addEventListener('click',()=>{
              if(!selected)return;
              createButton.disabled=true;

              sketchup.auto_cinematic_select(JSON.stringify({
                template:selected,
                quality:quality.value,
                framing:framing.value,
                duration:quality.value==='Sosyal Medya'?duration.value:''
              }));
            });
          </script>
        </body>
        </html>
      HTML
    end

    # Route groups also use the dedicated route Tag.
    unless singleton_class.method_defined?(:rev23_original_segmented_route_group)
      class << self
        alias_method :rev23_original_segmented_route_group, :rev19_segmented_route_group
      end
    end

    def rev19_segmented_route_group(segments, template)
      group = rev23_original_segmented_route_group(segments, template)
      DroneFlightRig.assign_route_tag_rev23(group)
      group
    end

    # Every Auto Cinematic page hides every route guide, not just the currently
    # generated one. Starting Scene playback therefore automatically clears the
    # guide lines without a separate visibility button.
    unless singleton_class.method_defined?(:rev23_original_add_page)
      class << self
        alias_method :rev23_original_add_page, :rev19_add_page
      end
    end

    def rev19_add_page(model, source_camera, eye, target, name, route_group)
      page =
        rev23_original_add_page(
          model,
          source_camera,
          eye,
          target,
          name,
          route_group
        )

      DroneFlightRig.hide_all_routes_in_page_rev23(page, model)
      page
    end

    # Social CUT is softened again: 0.10 seconds.
    def rev20_create_edit_social_scenes(controller, segments, total_count, route_group,
                                         template, quality_name, duration_seconds)
      model = Sketchup.active_model
      source_camera = model.active_view.camera
      stamp = Time.now.strftime('%H%M%S')
      counts = rev19_allocate_segment_counts(segments, total_count)

      endpoint_pause =
        duration_seconds >= 30.0 ?
          0.30 :
          0.18

      cut_count = [segments.length - 1, 0].max

      normal_transition_count =
        counts.inject(0) { |sum, count|
          sum + [count - 1, 0].max
        }

      transition_budget =
        [
          duration_seconds -
            endpoint_pause * 2.0 -
            cut_count * REV23_CUT_SECONDS,
          duration_seconds * 0.80
        ].max

      base_transition =
        transition_budget /
        [normal_transition_count, 1].max

      model.start_operation('Rev23 Sosyal Edit Scene Oluştur', true)

      global_index = 0

      segments.each_with_index do |segment, segment_index|
        count = counts[segment_index]
        cumulative = controller.rev13_build_cumulative(segment)
        total = cumulative[-1]

        count.times do |i|
          normalized =
            count <= 1 ?
              0.0 :
              i.to_f / (count - 1).to_f

          sample =
            controller.rev13_interpolated_sample(
              segment,
              cumulative,
              total * normalized
            )

          global_index += 1

          page =
            rev19_add_page(
              model,
              source_camera,
              sample[:point],
              controller.rev13_scene_camera_target(sample),
              format(
                'SOCIAL_%s_%s_%03d',
                safe_template_name(template),
                stamp,
                global_index
              ),
              route_group
            )

          is_cut_entry =
            segment_index > 0 &&
            i == 0

          is_first = global_index == 1

          is_last =
            segment_index == segments.length - 1 &&
            i == count - 1

          transition =
            if is_cut_entry
              REV23_CUT_SECONDS
            else
              edge =
                (Math.cos(Math::PI * normalized).abs) ** 4

              base_transition *
              (1.0 + 0.08 * edge)
            end

          delay =
            (is_first || is_last) ?
              endpoint_pause :
              0.0

          rev20_set_page_time(page, transition, delay)

          if page.respond_to?(:set_attribute)
            page.set_attribute(
              'DroneFlightRigAutoCinematic',
              'edit_segment',
              segment_index
            )

            page.set_attribute(
              'DroneFlightRigAutoCinematic',
              'soft_cut_entry',
              is_cut_entry
            )

            page.set_attribute(
              'DroneFlightRigAutoCinematic',
              'cut_seconds',
              is_cut_entry ? REV23_CUT_SECONDS : 0.0
            )
          end
        end
      end

      model.commit_operation
      global_index
    rescue StandardError
      model.abort_operation if model
      raise
    end

    # Final Rev23 selection pipeline.
    def rev20_process_selection(template, quality_name, framing_name, duration_name)
      controller = gallery_precheck
      return unless controller

      unless TEMPLATES.include?(template)
        UI.messagebox('Geçersiz Rev23 rota seçimi.')
        return
      end

      is_social_template = REV23_SOCIAL_TEMPLATES.include?(template)
      is_social_quality = quality_name == 'Sosyal Medya'

      if is_social_template != is_social_quality
        UI.messagebox(
          is_social_template ?
            'Bu CUT rotası Sosyal Medya profiline özeldir.' :
            'Sosyal Medya profilinde yalnız CUT rotaları kullanılır.'
        )
        return
      end

      context = build_context(template)
      return unless context
      context[:framing] = framing_name

      quality = QUALITY[quality_name] || QUALITY['Sinematik']
      route = rev21_final_route_data(template, context)

      unless route
        UI.messagebox('Rota oluşturulamadı.')
        return
      end

      route_group = nil
      total_length = 0.0
      scene_count = 0
      duration_seconds = nil

      if route[:edit]
        segments = route[:segments]
        total_length = rev19_total_segment_length(segments)
        route_group = rev19_segmented_route_group(segments, template)

        duration_seconds = rev19_target_seconds(duration_name)
        scene_count =
          rev19_scene_count_for_duration(
            duration_seconds,
            quality_name,
            edit: true
          )
      else
        samples = route[:samples]
        total_length = controller.rev13_route_length(samples)
        route_group =
          controller.rev13_create_physical_route(
            samples,
            total_length
          )

        route_group.name =
          "AUTO_CINEMATIC_#{safe_template_name(template)}_#{Time.now.strftime('%H%M%S')}"

        scene_count =
          automatic_scene_count(
            template,
            total_length,
            quality
          )
      end

      if total_length <= 0.000001
        UI.messagebox('Rota çok kısa.')
        return
      end

      route_group.set_attribute('DroneFlightRigRoute', 'auto_cinematic', true)
      route_group.set_attribute('DroneFlightRigRoute', 'template', template)
      route_group.set_attribute('DroneFlightRigRoute', 'quality', quality_name)
      route_group.set_attribute('DroneFlightRigRoute', 'framing', framing_name)
      route_group.set_attribute('DroneFlightRigRoute', 'planned_scene_count', scene_count)
      route_group.set_attribute('DroneFlightRigRoute', 'route_engine', 'REV23_CLEAN')
      route_group.set_attribute(
        'DroneFlightRigRoute',
        'target_duration_seconds',
        duration_seconds
      ) if is_social_quality

      # No verbose preview confirmation. The card itself is the preview.
      created =
        if route[:edit]
          rev20_create_edit_social_scenes(
            controller,
            route[:segments],
            scene_count,
            route_group,
            template,
            quality_name,
            duration_seconds
          )
        else
          create_scenes(
            controller,
            route[:samples],
            scene_count,
            route_group,
            template,
            quality_name,
            quality
          )
        end

      Sketchup.status_text =
        "🎬 Rev23 | #{template} | #{created} Scene"

      UI.messagebox(
        is_social_quality ?
          "#{created} Scene hazır. CUT geçişi: #{format('%.2f', REV23_CUT_SECONDS)} sn." :
          "#{created} Scene hazır."
      )
    rescue StandardError => e
      puts "[Drone][Auto Cinematic Rev23] #{e.class}: #{e.message}"
      puts e.backtrace.join("\n") if e.backtrace
      UI.messagebox("Auto Cinematic Rev23 hatası:\n\n#{e.message}")
    end
  end
end


# ============================================================================
# REV23 STARTUP MIGRATION
# Existing Drone FPV route groups are moved to the dedicated route Tag. There
# is intentionally NO new visibility button / toolbar.
# ============================================================================
begin
  model = Sketchup.active_model

  if model
    DroneFlightRig.route_groups_rev23(model).each do |group|
      DroneFlightRig.assign_route_tag_rev23(group)
    end
  end
rescue StandardError => e
  puts "[Drone][Rev23 Migration] #{e.class}: #{e.message}"
end


# ============================================================================
# REV25 - FOCUS-BOUND CINEMATIC PATH + RENDER SCENE SEPARATION
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    module_function

    REV25_ENGINE = 'REV25_FOCUS_PATH'.freeze unless const_defined?(:REV25_ENGINE)

    # Scale normalized templates from the selected object's true proportions.
    # No absolute-meter template is used.
    def rev25_scale(context)
      dims = dimensions(context)

      w = [dims[:width].to_f, 0.50.m.to_f].max
      d = [dims[:depth].to_f, 0.50.m.to_f].max
      h = [dims[:height].to_f, 0.50.m.to_f].max

      footprint = [w, d].max
      diagonal = Math.sqrt(w*w + d*d)

      {
        width: w,
        depth: d,
        height: h,
        horizontal: [footprint * 1.02, diagonal * 0.76, 1.20.m.to_f].max,
        vertical: h
      }
    end

    # Keep horizontal aim anchored to the user's Focus point. Vertical target
    # may follow the camera gently, but it is always derived from that Focus
    # and clamped to the selected building.
    def rev25_focus_target(context, eye, mode = :balanced)
      focus = context[:focus] || FocusLock.point
      return framing_target(context) unless focus

      bb = context[:bounds]
      h = [bb.max.z - bb.min.z, 0.50.m.to_f].max

      target_z =
        case mode
        when :low
          focus.z * 0.72 + (bb.min.z + h * 0.28) * 0.28
        when :high
          focus.z * 0.60 + (bb.min.z + h * 0.72) * 0.40
        when :follow
          desired = focus.z + (eye.z - focus.z) * 0.34
          [[desired, bb.min.z + h * 0.12].max, bb.max.z - h * 0.08].min
        else
          focus.z
        end

      Geom::Point3d.new(
        focus.x,
        focus.y,
        target_z
      )
    end

    # Rev23's route shape remains the trusted base, but every camera sample is
    # re-aimed to a Focus-derived target. This deliberately removes Rev24's
    # "independent from focus" behavior.
    def rev25_bind_samples_to_focus(samples, context, template)
      return samples unless samples

      mode =
        case template
        when /Alçaktan|Giriş/
          :low
        when /Üstten|Çatı|Yüksek/
          :high
        when /Yüksel|Yükseliş|160|İki Cephe/
          :follow
        else
          :balanced
        end

      samples.map do |sample|
        target = rev25_focus_target(context, sample[:point], mode)
        rebound = look_sample(sample[:point], target)
        rebound[:focus] = target
        rebound[:mode] = :auto
        rebound
      end
    end

    # Single-source route data: gallery preview and actual route call this same
    # method. Geometry remains building-relative through the Rev23 dimensions
    # engine, while camera aim is explicitly Focus-bound here.
    unless singleton_class.method_defined?(:rev25_rev23_final_route_data)
      class << self
        alias_method :rev25_rev23_final_route_data, :rev21_final_route_data
      end
    end

    def rev21_final_route_data(template, context)
      data = rev25_rev23_final_route_data(template, context)
      return nil unless data

      if data[:edit]
        data[:segments] =
          data[:segments].map do |segment|
            rev25_bind_samples_to_focus(segment, context, template)
          end
      else
        data[:samples] =
          rev25_bind_samples_to_focus(data[:samples], context, template)
      end

      data[:engine] = REV25_ENGINE
      data
    end

    # Remove success popups from successful Auto Cinematic generation.
    # Result is reported non-modally in the SketchUp status bar.
    unless singleton_class.method_defined?(:rev25_original_process_selection)
      class << self
        alias_method :rev25_original_process_selection, :rev20_process_selection
      end
    end

    def rev20_process_selection(template, quality_name, framing_name, duration_name)
      before_pages = Sketchup.active_model.pages.count
      rev25_original_process_selection(template, quality_name, framing_name, duration_name)
      after_pages = Sketchup.active_model.pages.count

      created = [after_pages - before_pages, 0].max

      if created > 0
        Sketchup.status_text =
          "🎬 #{template} | #{created} render Scene hazır | Focus bağlı"
      end
    end
  end

  # --------------------------------------------------------------------------
  # Smooth Route Preview
  #
  # Render Scene keys remain available for V-Ray, but preview camera motion is
  # a continuous timer-driven interpolation along the last generated route.
  # It does NOT jump Scene-to-Scene, therefore it avoids repeated Page easing.
  # --------------------------------------------------------------------------
  module SmoothRoutePreview
    @samples = nil
    @cumulative = nil
    @duration = 20.0
    @started_at = nil
    @timer = nil
    @controller = nil

    def self.set(samples, duration = nil)
      return unless samples && samples.length >= 2

      @samples = samples
      @controller = DroneFlightRig.instance_variable_get(:@flight_controller)
      return unless @controller

      @cumulative = @controller.rev13_build_cumulative(samples)
      total_m = @cumulative[-1] / 1.0.m.to_f
      @duration = duration || [[total_m / 3.2, 6.0].max, 45.0].min
    end

    def self.stop
      if @timer
        begin
          UI.stop_timer(@timer)
        rescue StandardError
        end
      end
      @timer = nil
      @started_at = nil
      true
    end

    def self.play
      return false unless @samples && @samples.length >= 2
      return false unless @controller && @cumulative

      stop
      @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      total = @cumulative[-1]
      view = Sketchup.active_model.active_view

      @timer =
        UI.start_timer(DroneFlightRig::Performance.timer_interval, true) do
         begin
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          t = (now - @started_at) / @duration

          if t >= 1.0
            t = 1.0
          end

          # Smoothstep only at the entire route endpoints, NOT at every Scene.
          eased = t * t * (3.0 - 2.0 * t)

          sample =
            @controller.rev13_interpolated_sample(
              @samples,
              @cumulative,
              total * eased
            )

          eye = sample[:point]
          target = @controller.rev13_scene_camera_target(sample)

          cam = view.camera
          cam.set(
            eye,
            target,
            Geom::Vector3d.new(0.0, 0.0, 1.0)
          )
          view.invalidate

          if t >= 1.0
            stop
            Sketchup.status_text = '▶ Pürüzsüz rota önizlemesi tamamlandı.'
          end
         rescue StandardError => e
          stop
          DroneFlightRig::Performance.log_once('Rota önizleme', e)
         end
        end

      true
    end
  end
end

# Capture the finalized route used by Auto Cinematic so render Scenes and the
# smooth preview are literally based on the same route.
module DroneFlightRig
  module AutoCinematic
    class << self
      unless method_defined?(:rev25_capture_final_route)
        alias_method :rev25_capture_final_route, :rev21_final_route_data
      end

      def rev21_final_route_data(template, context)
        data = rev25_capture_final_route(template, context)

        if data
          if data[:edit]
            DroneFlightRig::SmoothRoutePreview.set_segments(
              data[:segments]
            )
          else
            DroneFlightRig::SmoothRoutePreview.set(
              data[:samples]
            )
          end
        end

        data
      end
    end
  end
end

# Rev36: Bridge is strictly lazy-started only by Drone mode or Gamepad test UI.



# ============================================================================
# REV26 - GERCEK ROTA VERISINDEN 3B PERSPEKTIF GALERI
# ============================================================================
module DroneFlightRig
  module AutoCinematic
    module_function

    def rev26_project_xyz(x,y,z)
      [(x-y)*0.78, (x+y)*0.34-z*0.92]
    end

    def rev26_world_to_local3(point, context)
      center=framing_target(context)
      basis=route_basis(context, dimensions(context))
      dx=point.x-center.x
      dy=point.y-center.y
      [dx*basis[:rx]+dy*basis[:ry], dx*basis[:fx]+dy*basis[:fy], point.z-center.z]
    end

    def rev26_preview_svg(template, context)
      data=rev21_final_route_data(template, context)
      return '' unless data
      segments=data[:edit] ? data[:segments] : [data[:samples]]
      segments=segments.compact.select{|s|s && s.length>1}
      return '' if segments.empty?

      dims=dimensions(context)
      w=[dims[:width].to_f,1.0].max
      d=[dims[:depth].to_f,1.0].max
      h=[dims[:height].to_f,1.0].max
      route=segments.map{|seg|seg.map{|s|rev26_world_to_local3(s[:point],context)}}
      box=[[-w/2,-d/2,-h/2],[w/2,-d/2,-h/2],[w/2,d/2,-h/2],[-w/2,d/2,-h/2],
           [-w/2,-d/2,h/2],[w/2,-d/2,h/2],[w/2,d/2,h/2],[-w/2,d/2,h/2]]
      pp=(route.flatten(1)+box).map{|p|rev26_project_xyz(*p)}
      minx,maxx=pp.map(&:first).minmax; miny,maxy=pp.map(&:last).minmax
      scale=[280.0/[maxx-minx,0.001].max,154.0/[maxy-miny,0.001].max].min
      cv=lambda{|p|q=rev26_project_xyz(*p);[170+(q[0]-(minx+maxx)/2.0)*scale,96+(q[1]-(miny+maxy)/2.0)*scale]}
      bp=box.map{|p|cv.call(p)}
      edges=[[0,1],[1,2],[2,3],[3,0],[4,5],[5,6],[6,7],[7,4],[0,4],[1,5],[2,6],[3,7]]
      bsvg=edges.map{|a,b|%Q{<line x1="#{bp[a][0].round(1)}" y1="#{bp[a][1].round(1)}" x2="#{bp[b][0].round(1)}" y2="#{bp[b][1].round(1)}"/>}}.join
      paths=route.map{|seg|pts=seg.map{|p|cv.call(p)};ds=pts.each_with_index.map{|q,j|"#{j==0?'M':'L'} #{q[0].round(1)} #{q[1].round(1)}"}.join(' ');%Q{<path d="#{ds}"/>}}.join
      first=cv.call(route.first.first); last=cv.call(route.last.last)
      cuts=data[:edit] ? route[0...-1].map{|seg|q=cv.call(seg.last);%Q{<circle cx="#{q[0].round(1)}" cy="#{q[1].round(1)}" r="3" fill="#ffb347"/>}}.join : ''
      <<~SVG
      <svg viewBox="0 0 340 192" xmlns="http://www.w3.org/2000/svg">
       <rect width="340" height="192" rx="10" fill="#101821"/>
       <g stroke="#647383" stroke-width="1.25" fill="none">#{bsvg}</g>
       <g fill="none" stroke="#54b4ef" stroke-width="3.2" stroke-linecap="round" stroke-linejoin="round">#{paths}</g>
       #{cuts}
       <circle cx="#{first[0].round(1)}" cy="#{first[1].round(1)}" r="5" fill="#58d68d"/>
       <circle cx="#{last[0].round(1)}" cy="#{last[1].round(1)}" r="5" fill="#ff6b6b"/>
       <text x="#{(first[0]+7).round(1)}" y="#{(first[1]-6).round(1)}" fill="#d6f5e2" font-size="9">START</text>
       <text x="#{(last[0]+7).round(1)}" y="#{(last[1]-6).round(1)}" fill="#ffe0e0" font-size="9">FINAL</text>
      </svg>
      SVG
    rescue StandardError => e
      puts "[Drone][Rev26 Preview] #{e.class}: #{e.message}"
      ''
    end

    def rev21_preview_svg(template, context)
      rev26_preview_svg(template, context)
    end
  end
end


# ============================================================================
# REV28 - KONTROLCU TEST EKRANI / GUVENLI TEST MODU
# ============================================================================
module DroneFlightRig
  class FlightController
    # Panel kapanırken ham sayaçları mevcut değere eşitle.
    # Böylece panelde yapılan test basışları sonradan Scene/Focus/Reset olarak
    # uygulamaya düşmez.
    def rev27_sync_input_counters(data)
      return unless data

      @last_a_count     = data['a_count'].to_i
      @last_b_count     = data['b_count'].to_i
      @last_x_count     = data['x_count'].to_i
      @last_y_count     = data['y_count'].to_i
      @last_focus_count = data['focus_count'].to_i
      @last_walk_count  = data['walk_count'].to_i
      @last_route_count = data['route_count'].to_i
    end
  end

  module ControllerProfile
    @rev27_test_mode = false

    def self.test_mode?
      !!@rev27_test_mode
    end

    def self.rev27_sync_and_leave_test_mode
      raw = Receiver.rev25_raw_state

      if raw
        mapped = apply(raw)
        controller =
          DroneFlightRig.instance_variable_get(
            :@flight_controller
          )

        controller.rev27_sync_input_counters(mapped) if
          controller &&
          controller.respond_to?(:rev27_sync_input_counters)
      end

      @rev27_test_mode = false
    rescue StandardError => e
      puts "[Drone][Rev28 Test Sync] #{e.class}: #{e.message}"
      @rev27_test_mode = false
    end

    def self.rev27_select_options(options, selected)
      options.map do |label, value|
        sel = value == selected ? ' selected' : ''
        %Q{<option value="#{value}"#{sel}>#{label}</option>}
      end.join
    end

    # Complete replacement of Rev25/26 controller dialog.
    def self.open_dialog
      mapping = read

      # Rev36: opening the tester is an explicit request to access the gamepad.
      DroneFlightRig::BridgeLauncher.rev30_ensure_started

      if @dialog && @dialog.visible?
        @dialog.bring_to_front
        return
      end

      @rev27_test_mode = true

      @dialog =
        UI::HtmlDialog.new(
          dialog_title: 'OmniFly - Gamepad',
          preferences_key: 'DroneFPVControllerRev28',
          scrollable: true,
          resizable: true,
          width: 1120,
          height: 820,
          min_width: 920,
          min_height: 700,
          style: UI::HtmlDialog::STYLE_DIALOG
        )

      axes_json = JSON.generate(AXIS_OPTIONS)
      buttons_json = JSON.generate(BUTTON_OPTIONS)
      mapping_json = JSON.generate(mapping)

      html = <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1">
          <style>
            *{box-sizing:border-box}
            :root{
              --bg:#0b1117;
              --top:#05080b;
              --panel:#20262f;
              --panel2:#171d25;
              --line:#d8dde3;
              --muted:#939da9;
              --blue:#4aa4df;
              --blue2:#168bd2;
            }
            html,body{margin:0;background:var(--bg);color:#eef2f6;font-family:"Segoe UI",Arial,sans-serif}
            body{min-width:880px}
            .topline{
              height:42px;background:var(--top);display:flex;align-items:center;
              padding:0 28px;font-weight:650;font-size:14px;color:#d9dde2;
            }
            .tester{padding:20px 28px 8px}
            .device-name{text-align:center;font-size:23px;font-weight:500;margin:2px 0 2px}
            .device-sub{text-align:center;color:#8c98a6;font-size:12px;height:18px}
            .controller-wrap{width:790px;height:405px;margin:4px auto 0;position:relative}
            svg{width:100%;height:100%;overflow:visible}
            .ctl-line{fill:#0d131a;stroke:#d9dde2;stroke-width:4}
            .ctl-soft{fill:none;stroke:#727c88;stroke-width:2.4}
            .ctl-button{fill:#10161d;stroke:#d9dde2;stroke-width:3}
            .ctl-button.active{fill:var(--blue);stroke:#f0f7fc}
            .ctl-label{fill:#e5e9ed;font-size:24px;font-weight:700;text-anchor:middle;dominant-baseline:middle}
            .dpad-part{fill:#10161d;stroke:#d9dde2;stroke-width:2.5}
            .dpad-part.active{fill:var(--blue)}
            .stick-base{fill:#111820;stroke:#687481;stroke-width:2.2}
            .stick-cap{fill:#0d141c;stroke:#d9dde2;stroke-width:2.6}
            .stick-cap.active{stroke:var(--blue);stroke-width:4}
            .shoulder{fill:#111820;stroke:#d9dde2;stroke-width:2.8}
            .shoulder.active{fill:var(--blue);stroke:#f0f7fc}
            .shoulder-label{fill:#aeb8c3;font-size:10px;font-weight:700;text-anchor:middle}
            .trigger{fill:#151c24;stroke:#d9dde2;stroke-width:2.8}
            .trigger.active{fill:var(--blue)}
            .centerbtn{fill:#111820;stroke:#d9dde2;stroke-width:2.4}
            .live-grid{
              display:grid;grid-template-columns:1fr 1fr;gap:8px 20px;
              max-width:1080px;margin:0 auto 10px;
            }
            .live-row{
              height:48px;background:#222832;padding:0 14px;display:flex;
              align-items:center;justify-content:space-between;color:#dde2e7;font-size:15px;
            }
            .live-row span:last-child{color:#9ca6b2}
            .actions{
              display:flex;justify-content:center;gap:12px;margin:10px auto 18px;
            }
            button{
              border:0;border-radius:2px;background:#343a42;color:#e5e8ec;
              min-width:188px;padding:14px 18px;font-size:15px;cursor:pointer
            }
            button:hover{background:#414850}
            button.primary{background:#168bd2;color:white}
            .mapping-toggle{
              max-width:1080px;margin:0 auto;border-top:1px solid #222b36;
              padding:14px 0 18px;display:flex;justify-content:center
            }
            #mappingPanel{display:none;max-width:1080px;margin:0 auto 22px}
            #mappingPanel.open{display:block}
            .mapgrid{display:grid;grid-template-columns:1fr 1fr;gap:12px}
            .mapbox{background:#151c24;border:1px solid #29323d;padding:13px}
            .mapbox h3{margin:0 0 10px;font-size:12px;color:#aeb9c5;letter-spacing:.8px;text-transform:uppercase}
            .maprow{display:grid;grid-template-columns:150px 1fr 58px;align-items:center;gap:9px;margin:7px 0}
            .maprow label{font-size:13px}
            select{
              width:100%;background:#222a34;color:#eef2f6;border:1px solid #3a4552;
              border-radius:4px;padding:8px
            }
            .inv{font-size:11px;color:#9ba5b0;white-space:nowrap}
            .footer-note{text-align:center;color:#778492;font-size:11px;padding-bottom:12px}
            .test-pill{
              position:absolute;right:46px;top:16px;background:#152a38;border:1px solid #245c7d;
              color:#7cc9f5;padding:5px 9px;border-radius:999px;font-size:10px;font-weight:700
            }
          </style>
        </head>
        <body>
          <div class="topline">
            <span id="deviceId">Aygıt Teste Hazır</span>
          </div>

          <div class="tester">
            <div class="test-pill">TEST MODU • SKETCHUP GİRİŞİ KİLİTLİ</div>
            <div class="device-name" id="deviceName">Gamepad bekleniyor…</div>
            <div class="device-sub" id="deviceInfo"></div>

            <div class="controller-wrap">
              <svg viewBox="0 0 790 405" aria-label="Gamepad tester">
                <!-- Omuz tuşları L1/R1 + alt tetikler L2/R2 -->
                <path id="lbVisual" class="shoulder" d="M185 52 C205 24 258 22 281 53 L270 61 C246 48 216 48 194 61 Z"/>
                <path id="rbVisual" class="shoulder" d="M509 53 C532 22 585 24 605 52 L596 61 C574 48 544 48 520 61 Z"/>

                <path id="ltVisual" class="trigger" d="M199 61 C221 52 247 52 270 61 L264 75 L203 77 Z"/>
                <path id="rtVisual" class="trigger" d="M520 61 C543 52 569 52 591 61 L587 77 L526 75 Z"/>

                <text class="shoulder-label" x="230" y="44">L1</text>
                <text class="shoulder-label" x="560" y="44">R1</text>

                <!-- Ana gövde -->
                <path class="ctl-line" d="M170 69
                    C208 45 273 42 321 48
                    L469 48
                    C517 42 582 45 620 69
                    C650 93 666 139 676 184
                    L698 296
                    C706 340 682 379 647 391
                    C620 400 600 374 584 344
                    L539 260
                    C529 241 511 232 488 232
                    L302 232
                    C279 232 261 241 251 260
                    L206 344
                    C190 374 170 400 143 391
                    C108 379 84 340 92 296
                    L114 184
                    C124 139 140 93 170 69 Z"/>

                <!-- Touch/center -->
                <rect class="ctl-soft" x="305" y="62" width="180" height="93" rx="11"/>
                <circle class="centerbtn" cx="395" cy="105" r="24"/>
                <rect class="centerbtn" x="319" y="95" width="39" height="18" rx="9"/>
                <rect class="centerbtn" x="432" y="95" width="39" height="18" rx="9"/>
                <ellipse class="centerbtn" cx="395" cy="165" rx="12" ry="9"/>

                <!-- Dpad -->
                <path id="dpadUp" class="dpad-part" d="M221 86 h24 v31 h-24 z"/>
                <path id="dpadDown" class="dpad-part" d="M221 141 h24 v31 h-24 z"/>
                <path id="dpadLeft" class="dpad-part" d="M190 117 h31 v24 h-31 z"/>
                <path id="dpadRight" class="dpad-part" d="M245 117 h31 v24 h-31 z"/>
                <rect class="ctl-soft" x="221" y="117" width="24" height="24"/>

                <!-- Face -->
                <circle id="faceY" class="ctl-button" cx="551" cy="91" r="22"/><text class="ctl-label" x="551" y="92">Y</text>
                <circle id="faceX" class="ctl-button" cx="511" cy="132" r="22"/><text class="ctl-label" x="511" y="133">X</text>
                <circle id="faceB" class="ctl-button" cx="591" cy="132" r="22"/><text class="ctl-label" x="591" y="133">B</text>
                <circle id="faceA" class="ctl-button" cx="551" cy="173" r="22"/><text class="ctl-label" x="551" y="174">A</text>

                <!-- Analog -->
                <circle class="stick-base" cx="300" cy="221" r="47"/>
                <circle id="leftStick" class="stick-cap" cx="300" cy="221" r="30"/>
                <circle class="stick-base" cx="490" cy="221" r="47"/>
                <circle id="rightStick" class="stick-cap" cx="490" cy="221" r="30"/>
              </svg>
            </div>

            <div class="actions">
              <button id="copy">Panoya Kopyala</button>
              <button id="zero">Aygıt Girdilerini Sıfırla</button>
              <button id="mappingToggle">Tuş Atamalarını Düzenle</button>
            </div>

            <div class="live-grid">
              <div class="live-row"><span>Sol Omuz / L1</span><span id="lbValue">0</span></div>
              <div class="live-row"><span>Sağ Omuz / R1</span><span id="rbValue">0</span></div>
              <div class="live-row"><span>Sol Tetik / L2</span><span id="ltValue">0</span></div>
              <div class="live-row"><span>Sağ Tetik / R2</span><span id="rtValue">0</span></div>
              <div class="live-row"><span>Sol Analog Çubuk</span><span id="leftValue">0, 0</span></div>
              <div class="live-row"><span>Sağ Analog Çubuk</span><span id="rightValue">0, 0</span></div>
            </div>

            <div class="mapping-toggle"></div>

            <div id="mappingPanel">
              <div class="mapgrid">
                <div class="mapbox">
                  <h3>Analog Eksenler</h3>
                  <div class="maprow"><label>İleri / Geri</label><select id="move_y"></select><span class="inv"><input id="move_y_inv" type="checkbox"> Ters</span></div>
                  <div class="maprow"><label>Sağ / Sol</label><select id="move_x"></select><span class="inv"><input id="move_x_inv" type="checkbox"> Ters</span></div>
                  <div class="maprow"><label>Kamera Yaw</label><select id="look_x"></select><span class="inv"><input id="look_x_inv" type="checkbox"> Ters</span></div>
                  <div class="maprow"><label>Kamera Pitch</label><select id="look_y"></select><span class="inv"><input id="look_y_inv" type="checkbox"> Ters</span></div>
                </div>

                <div class="mapbox">
                  <h3>Uçuş</h3>
                  <div class="maprow"><label>Yaw Sol</label><select id="yaw_left"></select><span></span></div>
                  <div class="maprow"><label>Yaw Sağ</label><select id="yaw_right"></select><span></span></div>
                  <div class="maprow"><label>İrtifa Aşağı</label><select id="alt_down"></select><span></span></div>
                  <div class="maprow"><label>İrtifa Yukarı</label><select id="alt_up"></select><span></span></div>
                  <div class="maprow"><label>Yürüyüşte Koş</label><select id="run"></select><span></span></div>
                </div>

                <div class="mapbox">
                  <h3>Komut Tuşları</h3>
                  <div class="maprow"><label>Scene Kaydet</label><select id="scene"></select><span></span></div>
                  <div class="maprow"><label>Kamera Reset</label><select id="reset_action"></select><span></span></div>
                  <div class="maprow"><label>Zıplama</label><select id="jump"></select><span></span></div>
                  <div class="maprow"><label>4K Görüntü</label><select id="snapshot"></select><span></span></div>
                </div>

                <div class="mapbox">
                  <h3>D-Pad / Modlar</h3>
                  <div class="maprow"><label>Odak Kilidi</label><select id="focus"></select><span></span></div>
                  <div class="maprow"><label>Drone / Walk</label><select id="mode"></select><span></span></div>
                  <div class="maprow"><label>Rota Kaydı</label><select id="route"></select><span></span></div>
                </div>
              </div>

              <div class="actions">
                <button id="defaults">Varsayılana Dön</button>
                <button class="primary" id="save">Kaydet ve Uygula</button>
              </div>
            </div>

            <div class="footer-note">
              Bu pencere açıkken kontrolcü yalnız test edilir; Drone / Walk / Scene komutları SketchUp'a gönderilmez.
            </div>
          </div>

          <script>
            const axisOptions=#{axes_json};
            const buttonOptions=#{buttons_json};
            let mapping=#{mapping_json};
            let lastState=null;

            function fill(id,options,selected){
              const el=document.getElementById(id);
              el.innerHTML='';
              options.forEach(([label,value])=>{
                const o=document.createElement('option');
                o.value=value;o.textContent=label;
                if(value===selected)o.selected=true;
                el.appendChild(o);
              });
            }

            function load(m){
              ['move_x','move_y','look_x','look_y'].forEach(id=>fill(id,axisOptions,m[id]));
              ['yaw_left','yaw_right','alt_down','alt_up','run','scene','jump','snapshot','focus','mode','route'].forEach(id=>fill(id,buttonOptions,m[id]));
              fill('reset_action',buttonOptions,m.reset);
              ['move_x','move_y','look_x','look_y'].forEach(id=>{
                document.getElementById(id+'_inv').checked=!!m[id+'_inv'];
              });
            }

            function collect(){
              const m={};
              ['move_x','move_y','look_x','look_y'].forEach(id=>{
                m[id]=document.getElementById(id).value;
                m[id+'_inv']=document.getElementById(id+'_inv').checked;
              });
              ['yaw_left','yaw_right','alt_down','alt_up','run','scene','jump','snapshot','focus','mode','route'].forEach(id=>{
                m[id]=document.getElementById(id).value;
              });
              m.reset=document.getElementById('reset_action').value;
              return m;
            }

            const clamp=v=>Math.max(-1,Math.min(1,+v||0));

            window.updateControllerState=function(s){
              if(!s)return;
              lastState=s;
              const a=s.axes||{}, bp=s.button_pressed||{}, dp=s.dpad_pressed||{};

              document.getElementById('deviceName').textContent=s.device_name||s.source||'Gamepad';
              document.getElementById('deviceInfo').textContent=s.device_info||'';
              document.getElementById('deviceId').textContent=s.device_id||('Aygıt Testeği: '+(s.source||'Gamepad'));

              [['faceA','1'],['faceB','2'],['faceX','3'],['faceY','4']].forEach(([id,key])=>{
                document.getElementById(id).classList.toggle('active',!!bp[key]);
              });

              [['dpadUp','dpad_up'],['dpadDown','dpad_down'],['dpadLeft','dpad_left'],['dpadRight','dpad_right']].forEach(([id,key])=>{
                document.getElementById(id).classList.toggle('active',!!dp[key]);
              });

              const lx=clamp(a.x), ly=clamp(a.y);
              const rx=clamp(Math.abs(+a.z||0)>=Math.abs(+a.u||0)?a.z:a.u);
              const ry=clamp(Math.abs(+a.r||0)>=Math.abs(+a.v||0)?a.r:a.v);

              const ls=document.getElementById('leftStick');
              ls.setAttribute('cx',300+lx*15); ls.setAttribute('cy',221+ly*15);
              ls.classList.toggle('active',Math.abs(lx)>.08||Math.abs(ly)>.08);

              const rs=document.getElementById('rightStick');
              rs.setAttribute('cx',490+rx*15); rs.setAttribute('cy',221+ry*15);
              rs.classList.toggle('active',Math.abs(rx)>.08||Math.abs(ry)>.08);

              const lb=!!bp['5'], rb=!!bp['6'];
              const lt=!!bp['7'], rt=!!bp['8'];

              document.getElementById('lbVisual').classList.toggle('active',lb);
              document.getElementById('rbVisual').classList.toggle('active',rb);
              document.getElementById('ltVisual').classList.toggle('active',lt);
              document.getElementById('rtVisual').classList.toggle('active',rt);

              document.getElementById('lbValue').textContent=lb?'BASILI':'0';
              document.getElementById('rbValue').textContent=rb?'BASILI':'0';
              document.getElementById('ltValue').textContent=lt?'32767':'0';
              document.getElementById('rtValue').textContent=rt?'32767':'0';
              document.getElementById('leftValue').textContent=`${lx.toFixed(2)}, ${ly.toFixed(2)}`;
              document.getElementById('rightValue').textContent=`${rx.toFixed(2)}, ${ry.toFixed(2)}`;
            };

            document.getElementById('mappingToggle').onclick=()=>{
              const p=document.getElementById('mappingPanel');
              p.classList.toggle('open');
              document.getElementById('mappingToggle').textContent=
                p.classList.contains('open')?'Tuş Atamalarını Kapat':'Tuş Atamalarını Düzenle';
            };

            document.getElementById('copy').onclick=()=>{
              if(lastState) sketchup.controller_copy(JSON.stringify(lastState));
            };

            document.getElementById('zero').onclick=()=>sketchup.controller_zero();

            document.getElementById('save').onclick=()=>{
              sketchup.controller_save(JSON.stringify(collect()));
            };

            document.getElementById('defaults').onclick=()=>sketchup.controller_reset();

            load(mapping);
            setInterval(()=>sketchup.controller_status(),50);
          </script>
        </body>
        </html>
      HTML

      @dialog.set_html(html)

      @dialog.add_action_callback('controller_save') do |_ctx, payload|
        begin
          write(JSON.parse(payload.to_s))
          Sketchup.status_text = '🎮 Kontrolcü düzeni kaydedildi.'
        rescue StandardError => e
          UI.messagebox("Kontrolcü düzeni kaydedilemedi:\n\n#{e.message}")
        end
      end

      @dialog.add_action_callback('controller_reset') do |_ctx|
        reset!
        @dialog.execute_script("load(#{JSON.generate(read)});")
      end

      @dialog.add_action_callback('controller_copy') do |_ctx, payload|
        begin
          UI.set_clipboard_data(payload.to_s) if UI.respond_to?(:set_clipboard_data)
        rescue StandardError
        end
      end

      @dialog.add_action_callback('controller_zero') do |_ctx|
        # Bridge eksenleri bağlı anda merkezlediği için kullanıcıya güvenli bir
        # yeniden-merkezleme davranışı: sonraki release EXE protokolüne özel
        # komut eklenene kadar panel görselini nötrler.
        @dialog.execute_script(%Q{
          document.getElementById('leftValue').textContent='0, 0';
          document.getElementById('rightValue').textContent='0, 0';
        })
      end

      @dialog.add_action_callback('controller_status') do |_ctx|
        begin
          # REV33: panel itself pumps UDP. This makes gamepad detection independent
          # of Drone/Walk flight timers while TEST MODE is open.
          Receiver.get_data rescue nil
          raw = Receiver.rev25_raw_state

          if raw && @dialog && @dialog.visible?
            @dialog.execute_script(
              "window.updateControllerState(#{JSON.generate(raw)});"
            )
          end
        rescue StandardError => e
          puts "[Drone][Rev28 Controller UI] #{e.class}: #{e.message}"
        end
      end

      @dialog.set_on_closed do
        rev27_sync_and_leave_test_mode
        @dialog = nil
        DroneFlightRig::BridgeLauncher.rev36_stop_if_idle
      end

      @dialog.show
    rescue StandardError => e
      @rev27_test_mode = false
      @dialog = nil
      raise e
    end
  end

  # --------------------------------------------------------------------------
  # Receiver isolation: TEST MODU açıkken FlightController'a nil döner.
  # Ham paket yine saklandığı için panel 20 Hz canlı güncellenir.
  # --------------------------------------------------------------------------
  module Receiver
    class << self
      unless method_defined?(:rev27_source_get_data)
        alias_method :rev27_source_get_data, :get_data
      end

      def get_data
        data = rev27_source_get_data

        if DroneFlightRig::ControllerProfile.test_mode?
          return nil
        end

        data
      end
    end
  end
end


# ============================================================================
# REV28 - MULTI CUT SMOOTH PREVIEW
# Social Media routes may contain 2/3+ independent camera moves.
# Each segment is played smoothly and the jump between segments remains a CUT.
# ============================================================================
module DroneFlightRig
  module SmoothRoutePreview
    @segments = nil
    @segment_tables = nil
    @segment_durations = nil
    @segment_index = 0
    @segment_started_at = nil
    @cut_hold_until = nil
    @cut_seconds = 0.10

    def self.set(samples, duration = nil)
      return unless samples && samples.length >= 2

      @controller =
        DroneFlightRig.instance_variable_get(
          :@flight_controller
        )
      return unless @controller

      @samples = samples
      @cumulative =
        @controller.rev13_build_cumulative(
          samples
        )

      total_m =
        @cumulative[-1] / 1.0.m.to_f

      @duration =
        duration ||
        [[total_m / 3.2, 6.0].max, 45.0].min

      @segments = nil
      @segment_tables = nil
      @segment_durations = nil
    end

    def self.set_segments(segments)
      clean =
        Array(segments).compact.select {
          |s| s.respond_to?(:length) && s.length >= 2
        }

      return if clean.empty?

      @controller =
        DroneFlightRig.instance_variable_get(
          :@flight_controller
        )
      return unless @controller

      @segments = clean

      @segment_tables =
        clean.map {
          |segment|
          @controller.rev13_build_cumulative(
            segment
          )
        }

      lengths_m =
        @segment_tables.map {
          |table|
          table[-1] / 1.0.m.to_f
        }

      # Each edit gets enough time to be readable, while long moves remain
      # proportional to distance. No Scene-to-Scene easing is involved.
      @segment_durations =
        lengths_m.map {
          |meters|
          [[meters / 3.8, 2.2].max, 16.0].min
        }

      @samples = nil
      @cumulative = nil
      @segment_index = 0
      @segment_started_at = nil
      @cut_hold_until = nil
    end

    def self.rev28_set_camera(view, sample)
      return unless sample

      eye = sample[:point]

      target =
        @controller.rev13_scene_camera_target(
          sample
        )

      cam = view.camera

      cam.set(
        eye,
        target,
        Geom::Vector3d.new(
          0.0,
          0.0,
          1.0
        )
      )

      view.invalidate
    end

    def self.rev28_play_segments
      return false unless
        @segments &&
        @segment_tables &&
        @segment_durations &&
        !@segments.empty? &&
        @controller

      stop

      @segment_index = 0

      @segment_started_at =
        Process.clock_gettime(
          Process::CLOCK_MONOTONIC
        )

      @cut_hold_until = nil

      view =
        Sketchup.active_model.active_view

      # Start exactly on first frame.
      rev28_set_camera(
        view,
        @segments[0][0]
      )

      @timer =
        UI.start_timer(
          DroneFlightRig::Performance.timer_interval,
          true
        ) do
         begin
          now =
            Process.clock_gettime(
              Process::CLOCK_MONOTONIC
            )

          if @cut_hold_until
            if now < @cut_hold_until
              next
            end

            @cut_hold_until = nil

            @segment_started_at = now

            # Hard CUT: directly jump to the first camera of the next edit.
            rev28_set_camera(
              view,
              @segments[@segment_index][0]
            )
          end

          segment =
            @segments[@segment_index]

          table =
            @segment_tables[@segment_index]

          duration =
            @segment_durations[@segment_index]

          t =
            (now - @segment_started_at) /
            duration

          t = 1.0 if t > 1.0
          t = 0.0 if t < 0.0

          # Smooth only inside this camera move.
          # The boundary between two edits remains a real CUT.
          eased =
            t * t *
            (3.0 - 2.0 * t)

          total =
            table[-1]

          sample =
            @controller.rev13_interpolated_sample(
              segment,
              table,
              total * eased
            )

          rev28_set_camera(
            view,
            sample
          )

          if t >= 1.0
            if @segment_index <
               @segments.length - 1

              @segment_index += 1

              @cut_hold_until =
                now + @cut_seconds

              Sketchup.status_text =
                "✂ CUT #{@segment_index}/#{@segments.length - 1}"

            else
              stop

              Sketchup.status_text =
                "▶ #{@segments.length} hareketli rota önizlemesi tamamlandı."
            end
          end
         rescue StandardError => e
          stop
          DroneFlightRig::Performance.log_once('Rota önizleme', e)
         end
        end

      true
    end

    class << self
      unless method_defined?(:rev28_single_play)
        alias_method :rev28_single_play, :play
      end
    end

    def self.playing?
      !@timer.nil?
    end

    # Oynatılıyorsa durdurur, değilse başlatır. false: oynatılacak rota yok.
    def self.toggle
      if playing?
        stop
        Sketchup.status_text = '⏹ Rota önizlemesi durduruldu.'
        return true
      end

      if DroneFlightRig::Guard.locked?
        DroneFlightRig::Guard.refuse('Rota Önizleme')
        return true
      end

      play
    end

    def self.play
      if @segments &&
         @segments.length > 0

        rev28_play_segments
      else
        rev28_single_play
      end
    end

    def self.stop
      if @timer
        begin
          UI.stop_timer(@timer)
        rescue StandardError
        end
      end

      @timer = nil
      @started_at = nil
      @segment_started_at = nil
      @cut_hold_until = nil
      true
    end
  end
end



# ============================================================================
# REV29 - 360 PHOTOSPHERE MODULU
# 1) Zemine tıkla -> kamera +165 cm
# 2) 6 küp yüzü render et -> 8192x4096 equirectangular panorama
# 3) Herhangi bir 2:1 JPG/PNG'yi tam ekran 360 viewer'da aç
# ============================================================================
module DroneFlightRig
  module PhotoSphere
    CAMERA_HEIGHT = 1.65.m.to_f
    FACE_FOV = 100.0
    # SketchUp'ın varsayılan ışık oranı (Shadows > Light / Dark).
    DEFAULT_LIGHT = 80
    DEFAULT_DARK = 45
    ATTR_DICT = 'DroneFPVPhotoSphere'.freeze
    ATTR_CAMERA = 'camera_point'.freeze

    @viewer = nil
    @job = nil
    @worker = nil
    @convert = nil

    class PlaceCameraTool
      def initialize
        @ip = Sketchup::InputPoint.new
      end

      def activate
        Sketchup.status_text =
          '🌐 360 kamera: zeminde bir noktaya tıkla. Kamera otomatik +165 cm yerleşir.'
      end

      def onMouseMove(_flags, x, y, view)
        @ip.pick(view, x, y)
        view.tooltip = @ip.tooltip if @ip.valid?
        view.invalidate
      end

      def draw(view)
        return unless @ip.valid?
        p = @ip.position
        top = Geom::Point3d.new(p.x, p.y, p.z + CAMERA_HEIGHT)
        view.drawing_color = 'cyan'
        view.line_width = 2
        view.draw(GL_LINES, p, top)
        view.draw_points([top], 12, 3, 'cyan')
      end

      def onLButtonDown(_flags, x, y, view)
        @ip.pick(view, x, y)
        return unless @ip.valid?

        floor = @ip.position
        point =
          Geom::Point3d.new(
            floor.x,
            floor.y,
            floor.z + CAMERA_HEIGHT
          )

        PhotoSphere.store_camera(point)
        Sketchup.active_model.select_tool(nil)

        Sketchup.status_text =
          "🌐 360 kamera yerleştirildi | Zemin +165 cm"
      end

      def onCancel(_reason, _view)
        Sketchup.status_text = ''
      end
    end

    def self.store_camera(point)
      model = Sketchup.active_model
      model.start_operation('OmniFly 360 Kamera', true)
      model.set_attribute(
        ATTR_DICT,
        ATTR_CAMERA,
        [point.x, point.y, point.z]
      )

      # Eski marker'ı temizle.
      model.entities.grep(Sketchup::Group).each do |g|
        if g.get_attribute(ATTR_DICT, 'camera_marker', false)
          g.erase! if g.valid?
        end
      end

      group = model.entities.add_group
      group.name = 'OmniFly - 360 Kamera'
      group.set_attribute(ATTR_DICT, 'camera_marker', true)

      r = 0.08.m.to_f
      e = group.entities
      x1 = Geom::Point3d.new(point.x-r, point.y, point.z)
      x2 = Geom::Point3d.new(point.x+r, point.y, point.z)
      y1 = Geom::Point3d.new(point.x, point.y-r, point.z)
      y2 = Geom::Point3d.new(point.x, point.y+r, point.z)
      z1 = Geom::Point3d.new(point.x, point.y, point.z-r)
      z2 = Geom::Point3d.new(point.x, point.y, point.z+r)
      e.add_line(x1,x2); e.add_line(y1,y2); e.add_line(z1,z2)
      model.commit_operation
    rescue StandardError => e
      model.abort_operation if model
      UI.messagebox("360 kamera yerleştirilemedi:\n\n#{e.message}")
    end

    def self.camera_point
      arr =
        Sketchup.active_model.get_attribute(
          ATTR_DICT,
          ATTR_CAMERA,
          nil
        )

      return nil unless arr.is_a?(Array) && arr.length == 3
      Geom::Point3d.new(*arr.map(&:to_f))
    end

    def self.place_camera
      return DroneFlightRig::Guard.refuse('360 Kamera') if DroneFlightRig::Guard.locked?

      Sketchup.active_model.select_tool(
        PlaceCameraTool.new
      )
    end

    def self.desktop_dir
      home =
        ENV['USERPROFILE'] ||
        ENV['HOME'] ||
        Dir.home

      candidates = [
        File.join(home, 'Desktop'),
        File.join(home, 'Masaüstü')
      ]

      candidates.find { |p| File.directory?(p) } || home
    end

    def self.worker_exe
      File.join(
        File.dirname(__FILE__),
        'bin',
        'PanoramaWorker',
        'PanoramaWorker.exe'
      )
    end

    def self.worker_py
      File.join(
        File.dirname(__FILE__),
        'omnifly_panorama_worker_rev35.py'
      )
    end

    def self.capturing?
      !@job.nil?
    end

    def self.capture_face(view, point, dir, up, filepath, size, antialias = true)
      camera = Sketchup::Camera.new(point, point.offset(dir, 1.0), up, true, FACE_FOV)
      camera.aspect_ratio = 1.0
      view.camera = camera
      view.refresh

      saved = view.write_image(
        filename: filepath,
        width: size,
        height: size,
        antialias: antialias,
        transparent: false
      )
      raise "Kare yazılamadı: #{File.basename(filepath)}" unless saved && File.file?(filepath)
    end

    # Camera nesnesi clone edilmez: kopya aynı native nesneyi gösterebilir.
    def self.camera_state(camera)
      {
        eye: camera.eye, target: camera.target, up: camera.up,
        perspective: camera.perspective?,
        fov: camera.perspective? ? camera.fov : 30.0,
        height: camera.perspective? ? nil : camera.height,
        aspect: camera.aspect_ratio
      }
    end

    def self.restore_camera(view, state)
      camera = Sketchup::Camera.new(
        state[:eye], state[:target], state[:up], state[:perspective], state[:fov]
      )
      camera.height = state[:height] unless state[:perspective]
      camera.aspect_ratio = state[:aspect]
      view.camera = camera
      view.invalidate
    end

    # Bakış yönüne göre değişen aydınlatma yerine dünya sabitli varsayılan ışık.
    # Zaten istenen değerdeyse model hiç değiştirilmez.
    def self.prepare_scene(model)
      wanted = {}
      unless Performance.skip_lighting?
        wanted = { 'UseSunForAllShading' => true,
                   'Light' => DEFAULT_LIGHT, 'Dark' => DEFAULT_DARK }
      end
      info = model.shadow_info
      saved = {}
      wanted.each { |key, value| saved[key] = info[key] unless info[key] == value }
      markers = model.entities.grep(Sketchup::Group).select do |g|
        g.valid? && !g.hidden? && g.get_attribute(ATTR_DICT, 'camera_marker', false)
      end

      return { info: saved, markers: markers } if saved.empty? && markers.empty?

      model.start_operation('OmniFly 360 hazırlık', true)
      begin
        markers.each { |marker| marker.hidden = true }
        saved.each_key { |key| info[key] = wanted[key] }
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end

      { info: saved, markers: markers }
    end

    # Rev36.2: "transparent" birleştirme kaldırıldı; çökme bu adımdaydı.
    def self.restore_scene(model, state)
      return if state[:info].empty? && state[:markers].empty?

      model.start_operation('OmniFly 360 geri yükle', true)
      begin
        state[:info].each { |key, value| model.shadow_info[key] = value unless value.nil? }
        state[:markers].each { |marker| marker.hidden = false if marker.valid? }
        model.commit_operation
      rescue StandardError
        model.abort_operation
        raise
      end
    end

    def self.face_directions
      list = []
      12.times do |i|
        a = i * Math::PI / 6.0
        dir = Geom::Vector3d.new(Math.sin(a), Math.cos(a), 0.0)
        list << [format('h%02d', i), dir, Geom::Vector3d.new(0, 0, 1)]
      end
      list << ['up', Geom::Vector3d.new(0, 0, 1), Geom::Vector3d.new(0, 1, 0)]
      list << ['down', Geom::Vector3d.new(0, 0, -1), Geom::Vector3d.new(0, -1, 0)]
      list
    end

    WORKER_TIMEOUT = 900.0

    def self.now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def self.capture
      return unless Sketchup.active_model
      if @job || @worker
        Sketchup.status_text = 'Önceki 360 işlemi henüz bitmedi. Lütfen bekle.'
        return
      end
      return unless DroneFlightRig::Guard.acquire(:pano, '360 PhotoSphere', true)

      begin
        start_capture
      ensure
        # Çekim başlamadıysa (iptal / hata) kilit hemen bırakılır.
        DroneFlightRig::Guard.release(:pano) unless @job
      end
    end

    def self.start_capture
      model = Sketchup.active_model
      temp_dir = nil
      point = camera_point
      unless point
        UI.messagebox(
          "Önce 360 Kamera Yerleştir aracını kullanarak zeminde bir kamera noktası seç."
        )
        return
      end

      level = Performance.choose_level(:pano, 'OmniFly - 360 Kalitesi')
      return unless level

      controller = DroneFlightRig.instance_variable_get(:@flight_controller)
      if controller && controller.running
        controller.stop
        DroneFlightRig::BridgeLauncher.rev36_stop_if_idle
      end
      DroneFlightRig::SmoothRoutePreview.stop
      model.select_tool(nil)

      spec = Performance.spec(level)
      stamp = Time.now.strftime('%Y%m%d_%H%M%S')
      temp_dir = Dir.mktmpdir("OmniFly_Pano_#{stamp}_")
      output = File.join(
        desktop_dir,
        "OmniFly_PhotoSphere_#{stamp}_#{spec[:pano].join('x')}.png"
      )

      view = model.active_view
      job = {
        model: model, view: view, point: point, level: level,
        temp_dir: temp_dir, output: output, queue: face_directions,
        camera: camera_state(view.camera), phase: :render, busy: false
      }
      DroneFlightRig::CrashWatch.begin('360', level)
      job[:scene] = prepare_scene(model)
      @job = job
      puts "[OmniFly][360] Çekim başladı: #{spec[:label]}, kare #{spec[:face]} px"
      # Her tikte tek adım: ekran kartı ve arayüz arada nefes alır.
      @job[:timer] = UI.start_timer(spec[:capture_delay], true) { capture_step }
    rescue StandardError => e
      if @job
        finish_capture(e)
      else
        DroneFlightRig::CrashWatch.finish
        FileUtils.rm_rf(temp_dir) if temp_dir
        Performance.log_once('360', e)
        UI.messagebox("PhotoSphere oluşturulurken hata oluştu:\n\n#{e.message}")
      end
    end

    def self.same_model?(model)
      Sketchup.active_model == model && (!model.respond_to?(:valid?) || model.valid?)
    end

    def self.capture_step
      job = @job
      return unless job && !job[:busy]

      job[:busy] = true
      raise 'Model çekim sırasında değişti.' unless same_model?(job[:model])

      case job[:phase]
      when :render
        spec = Performance.spec(job[:level])
        name, dir, up = job[:queue].shift
        DroneFlightRig::CrashWatch.step("kare #{name}")
        capture_face(
          job[:view], job[:point], dir, up,
          File.join(job[:temp_dir], "#{name}.png"),
          spec[:face], spec[:antialias]
        )
        Sketchup.status_text = "360 çekim: #{14 - job[:queue].length}/14"
        job[:phase] = :restore_camera if job[:queue].empty?
      when :restore_camera
        DroneFlightRig::CrashWatch.step('kamera geri yükleme')
        restore_camera(job[:view], job[:camera])
        job[:camera] = nil
        job[:phase] = :restore_scene
      when :restore_scene
        DroneFlightRig::CrashWatch.step('sahne geri yükleme')
        restore_scene(job[:model], job[:scene])
        job[:scene] = nil
        job[:phase] = :launch
      else
        finish_capture(nil)
        return
      end
      job[:busy] = false
    rescue StandardError => e
      finish_capture(e)
    end

    def self.finish_capture(error)
      job = @job
      return unless job

      @job = nil
      UI.stop_timer(job[:timer]) if job[:timer]
      begin
        # Yarıda kalan çekimde geri alınmamış ne varsa geri al.
        if same_model?(job[:model])
          restore_camera(job[:view], job[:camera]) if job[:camera]
          restore_scene(job[:model], job[:scene]) if job[:scene]
        end
      rescue StandardError => e
        Performance.log_once('360 geri yükleme', e)
      end
      DroneFlightRig::CrashWatch.finish

      if error
        FileUtils.rm_rf(job[:temp_dir])
        Performance.log_once('360', error)
        UI.messagebox("360 çekimi tamamlanamadı:\n\n#{error.message}")
      else
        launch_worker(job[:temp_dir], job[:output], job[:level])
      end
    ensure
      if job
        if @worker
          DroneFlightRig::Guard.to_background(:pano, '360 birleştirme')
        else
          DroneFlightRig::Guard.release(:pano)
        end
      end
    end

    def self.abort_capture
      job = @job
      return unless job

      @job = nil
      UI.stop_timer(job[:timer]) if job[:timer]
      FileUtils.rm_rf(job[:temp_dir])
      DroneFlightRig::CrashWatch.finish
      DroneFlightRig::Guard.release(:pano)
    end

    def self.worker_command
      return [worker_exe] if File.file?(worker_exe)
      return ['py', worker_py] if File.file?(worker_py)

      nil
    end

    def self.launch_worker(temp_dir, output, level)
      spec = Performance.spec(level)
      command = worker_command
      raise 'PanoramaWorker bulunamadı (bin\\PanoramaWorker).' unless command

      pid = Process.spawn(
        *command,
        '--input', temp_dir,
        '--output', output,
        '--width', spec[:pano][0].to_s,
        '--height', spec[:pano][1].to_s,
        '--face-fov', FACE_FOV.to_s,
        '--band', spec[:band].to_s,
        '--low-priority'
      )
      DroneFlightRig::Rev34Runtime.track(pid)
      @worker = { pid: pid, output: output, temp_dir: temp_dir, started: now }
      @worker[:timer] = UI.start_timer(1.0, true) { check_worker }
      Sketchup.status_text = '🌐 360 PhotoSphere arka planda işleniyor…'
    rescue StandardError => e
      FileUtils.rm_rf(temp_dir)
      DroneFlightRig::Rev34Runtime.log(e, 'PhotoSphere.launch_worker')
      UI.messagebox("PanoramaWorker başlatılamadı:\n\n#{e.message}")
    end

    # nil: hâlâ çalışıyor; true / false: bitti.
    def self.poll(task, limit)
      result = Process.waitpid2(task[:pid], Process::WNOHANG)
      return result[1].success? && File.file?(task[:output]) if result
      return nil if now - task[:started] < limit

      Process.kill('KILL', task[:pid]) rescue nil
      Process.detach(task[:pid]) rescue nil
      false
    rescue Errno::ECHILD
      File.file?(task[:output])
    end

    def self.check_worker
      worker = @worker
      return unless worker

      success = poll(worker, WORKER_TIMEOUT)
      return if success.nil?

      @worker = nil
      UI.stop_timer(worker[:timer])
      DroneFlightRig::Guard.end_background
      DroneFlightRig::Rev34Runtime.untrack(worker[:pid])
      FileUtils.rm_rf(worker[:temp_dir])

      if success
        puts "[OmniFly][360] Hazır: #{worker[:output]}"
        Sketchup.status_text = "✅ 360 hazır: #{worker[:output]}"
      else
        FileUtils.rm_f("#{worker[:output]}.part")
        log = "#{worker[:output]}.error.txt"
        detail = File.file?(log) ? File.read(log, encoding: 'UTF-8').scrub : 'Ayrıntı yok (işlem kapandı veya zaman aşımı).'
        detail = detail[-600, 600] || detail
        puts "[OmniFly][360] Worker hatası: #{detail}"
        DroneFlightRig::Guard.message("360 görüntü birleştirilemedi:\n\n#{detail}")
      end
    end

    VIEWER_DIRECT_EXT = %w[.jpg .jpeg .png .webp].freeze
    VIEWER_CONVERT_EXT = %w[.jpe .jfif .bmp .gif .tif .tiff .heic .heif .avif .ico .ppm .pgm .tga .dds .jp2 .j2k .psd].freeze
    @viewer_temp_file = nil

    CONVERT_TIMEOUT = 180.0

    def self.convert_viewer_file(file)
      ext = File.extname(file).downcase
      raise "Desteklenmeyen görüntü formatı: #{ext}" unless VIEWER_CONVERT_EXT.include?(ext)
      command = worker_command
      raise "PanoramaWorker bulunamadı: #{worker_exe}" unless command

      out = File.join(Dir.tmpdir, "OmniFly_Viewer_#{Process.pid}_#{Time.now.to_i}_#{rand(100000)}.png")
      pid = Process.spawn(*command, '--convert', file, '--output', out, out: File::NULL, err: File::NULL)
      DroneFlightRig::Rev34Runtime.track(pid)
      task = { pid: pid, output: out, started: now }
      @convert = task
      DroneFlightRig::Guard.to_background(:viewer, 'Görüntü dönüştürme')
      Sketchup.status_text = 'Görüntü dönüştürülüyor…'
      task[:timer] = UI.start_timer(0.5, true) { check_convert }
    end

    def self.check_convert
      task = @convert
      return unless task

      success = poll(task, CONVERT_TIMEOUT)
      return if success.nil?

      @convert = nil
      UI.stop_timer(task[:timer])
      DroneFlightRig::Guard.end_background
      DroneFlightRig::Rev34Runtime.untrack(task[:pid])
      unless success
        DroneFlightRig::Guard.message('Görüntü dönüştürülemedi.')
        return
      end
      @viewer_temp_file = task[:output]
      show_viewer(task[:output])
    rescue StandardError => e
      DroneFlightRig::Guard.message("360 görüntü açılamadı:\n\n#{e.message}")
    end

    def self.cleanup_viewer_temp
      if @viewer_temp_file && File.file?(@viewer_temp_file)
        File.delete(@viewer_temp_file) rescue nil
      end
      @viewer_temp_file = nil
    end

    def self.open_viewer
      return unless DroneFlightRig::Guard.acquire(:viewer, '360 Görüntüleyici', true)

      file = UI.openpanel(
        'OmniFly • 360 PhotoSphere Aç',
        desktop_dir,
        '360 Görüntüler|*.jpg;*.jpeg;*.png;*.webp;*.jpe;*.jfif;*.bmp;*.gif;*.tif;*.tiff;*.heic;*.heif;*.avif;*.ico;*.ppm;*.pgm;*.tga;*.dds;*.jp2;*.j2k;*.psd||'
      )
      return unless file && File.file?(file)
      cleanup_viewer_temp
      if VIEWER_DIRECT_EXT.include?(File.extname(file).downcase)
        show_viewer(file)
      else
        convert_viewer_file(file)
      end
    rescue StandardError => e
      UI.messagebox("360 görüntü açılamadı:\n\n#{e.message}")
    ensure
      DroneFlightRig::Guard.release(:viewer)
    end

    def self.viewer_html(file)
      encoded = file.tr('\\', '/').gsub(/[^A-Za-z0-9\-_.~\/:]/) do |char|
        char.bytes.map { |byte| format('%%%02X', byte) }.join
      end
      url_json = JSON.generate("file:///#{encoded.sub(%r{\A/+}, '')}")
      max_texture = Performance.spec[:viewer_max]

      <<~HTML
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style>
            html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#000}
            canvas{width:100%;height:100%;display:block;cursor:grab}
            canvas.drag{cursor:grabbing}
            .hud{
              position:fixed;left:16px;bottom:14px;
              color:#fff;background:rgba(0,0,0,.45);
              padding:7px 10px;border-radius:7px;
              font:12px "Segoe UI",Arial,sans-serif;
              user-select:none
            }
          </style>
        </head>
        <body>
          <canvas id="c"></canvas>
          <div class="hud">Sürükle: Bakış • Tekerlek: Zoom • Çift tık: Sıfırla</div>
          <script>
          const canvas=document.getElementById('c');
          const gl=canvas.getContext('webgl',{antialias:true});
          if(!gl){document.body.innerHTML='<div style="color:white;padding:30px">WebGL kullanılamıyor.</div>';}

          const vs=`
            attribute vec2 p;
            varying vec2 uv;
            void main(){uv=p*.5+.5;gl_Position=vec4(p,0.,1.);}
          `;
          const fs=`
            precision highp float;
            varying vec2 uv;
            uniform sampler2D tex;
            uniform vec2 res;
            uniform float yaw;
            uniform float pitch;
            uniform float fov;
            const float PI=3.141592653589793;

            vec3 rotY(vec3 v,float a){
              float c=cos(a),s=sin(a);
              return vec3(c*v.x+s*v.z,v.y,-s*v.x+c*v.z);
            }
            vec3 rotX(vec3 v,float a){
              float c=cos(a),s=sin(a);
              return vec3(v.x,c*v.y-s*v.z,s*v.y+c*v.z);
            }

            void main(){
              vec2 q=(uv-.5)*2.;
              q.x*=res.x/res.y;
              float z=1./tan(fov*.5);
              vec3 d=normalize(vec3(q.x,q.y,z));
              d=rotX(d,pitch);
              d=rotY(d,yaw);

              float lon=atan(d.x,d.z);
              float lat=asin(clamp(d.y,-1.,1.));
              vec2 tuv=vec2(lon/(2.*PI)+.5,.5-lat/PI);
              gl_FragColor=texture2D(tex,tuv);
            }
          `;

          function shader(type,src){
            const s=gl.createShader(type);gl.shaderSource(s,src);gl.compileShader(s);return s;
          }
          const prog=gl.createProgram();
          gl.attachShader(prog,shader(gl.VERTEX_SHADER,vs));
          gl.attachShader(prog,shader(gl.FRAGMENT_SHADER,fs));
          gl.linkProgram(prog);gl.useProgram(prog);

          const buf=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,buf);
          gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([-1,-1,1,-1,-1,1,-1,1,1,-1,1,1]),gl.STATIC_DRAW);
          const loc=gl.getAttribLocation(prog,'p');gl.enableVertexAttribArray(loc);gl.vertexAttribPointer(loc,2,gl.FLOAT,false,0,0);

          const U={
            res:gl.getUniformLocation(prog,'res'),
            yaw:gl.getUniformLocation(prog,'yaw'),
            pitch:gl.getUniformLocation(prog,'pitch'),
            fov:gl.getUniformLocation(prog,'fov')
          };

          let yaw=0,pitch=0,fov=75*Math.PI/180;
          let dragging=false,lx=0,ly=0;

          // WebGL1 + REPEAT yalnız 2'nin kuvveti dokularda çalışır (aksi halde siyah).
          function potFloor(n){let p=1;while(p*2<=n)p*=2;return p;}
          function fail(text){
            document.body.innerHTML='<div style="color:#fff;padding:30px;font-family:Segoe UI">'+text+'</div>';
          }
          const img=new Image();
          img.onerror=()=>fail('Görüntü dosyası okunamadı.');
          img.onload=()=>{
            try{
              const cap=potFloor(Math.min(#{max_texture},gl.getParameter(gl.MAX_TEXTURE_SIZE)));
              const w=Math.min(potFloor(img.width),cap), h=Math.min(potFloor(img.height),cap);
              let source=img;
              if(w!==img.width||h!==img.height){
                source=document.createElement('canvas');
                source.width=w;source.height=h;
                source.getContext('2d').drawImage(img,0,0,w,h);
              }
              const t=gl.createTexture();gl.bindTexture(gl.TEXTURE_2D,t);
              gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.REPEAT);
              gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
              gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
              gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.LINEAR);
              gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL,false);
              gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,source);
              draw();
            }catch(e){fail('Görüntü ekran kartına yüklenemedi: '+e.message);}
          };
          img.src=#{url_json};

          function resize(){
            const dpr=window.devicePixelRatio||1;
            canvas.width=Math.floor(innerWidth*dpr);
            canvas.height=Math.floor(innerHeight*dpr);
            gl.viewport(0,0,canvas.width,canvas.height);
          }
          function draw(){
            resize();
            gl.uniform2f(U.res,canvas.width,canvas.height);
            gl.uniform1f(U.yaw,yaw);
            gl.uniform1f(U.pitch,pitch);
            gl.uniform1f(U.fov,fov);
            gl.drawArrays(gl.TRIANGLES,0,6);
          }
          addEventListener('resize',draw);
          canvas.onmousedown=e=>{dragging=true;lx=e.clientX;ly=e.clientY;canvas.classList.add('drag')};
          onmouseup=()=>{dragging=false;canvas.classList.remove('drag')};
          onmousemove=e=>{
            if(!dragging)return;
            const baseFov=75*Math.PI/180;
            const zoomRatio=Math.max(.22,Math.min(1.35,fov/baseFov));
            const sensitivity=.0044*Math.pow(zoomRatio,.90);
            yaw-=(e.clientX-lx)*sensitivity;
            pitch-=(e.clientY-ly)*sensitivity;
            pitch=Math.max(-1.5,Math.min(1.5,pitch));
            lx=e.clientX;ly=e.clientY;draw();
          };
          canvas.onwheel=e=>{
            fov+=e.deltaY*.0008;
            fov=Math.max(25*Math.PI/180,Math.min(105*Math.PI/180,fov));
            draw();e.preventDefault();
          };
          canvas.ondblclick=()=>{yaw=0;pitch=0;fov=75*Math.PI/180;draw()};
          </script>
        </body>
        </html>
      HTML
    end

    def self.show_viewer(file)
      @viewer.close if @viewer && @viewer.visible? rescue nil

      @viewer =
        UI::HtmlDialog.new(
          dialog_title: 'OmniFly - 360 PhotoSphere',
          preferences_key: 'DroneFPVPhotoSphereViewer',
          scrollable: false,
          resizable: true,
          width: 1280,
          height: 720,
          min_width: 800,
          min_height: 500,
          style: UI::HtmlDialog::STYLE_DIALOG
        )

      @viewer.set_html(
        viewer_html(file)
      )
      @viewer.center
      @viewer.show
    end
  end
end


# ============================================================================
# REV33 - RELEASE POLISH
# * Bridge auto-launch retry / dev fallback / health status
# * Tooltips = tool name only
# * Dynamic toolbar help panel (reads current controller mapping)
# * Panorama viewer orientation reset
# ============================================================================

module DroneFlightRig
  module BridgeLauncher
    @rev30_retry_timer = nil
    @rev30_attempts = 0
    @rev30_max_attempts = 8

    def self.rev30_bridge_source
      File.join(
        File.dirname(__FILE__),
        'bridge_source',
        'omnifly_bridge_rev35.py'
      )
    end

    def self.rev30_running?
      raw =
        DroneFlightRig::Receiver.rev25_raw_state rescue nil

      raw && raw.is_a?(Hash)
    end

    def self.rev30_log(message)
      path = File.join(Dir.tmpdir, 'OmniFly_Bridge.log')
      File.open(path, 'a:utf-8') { |f| f.puts("[#{Time.now}] #{message}") }
    rescue StandardError
    end

    def self.bridge_process_alive?
      return false unless @pid
      Process.waitpid(@pid, Process::WNOHANG).nil?
    rescue StandardError
      false
    end

    def self.rev30_start_once
      return true if rev30_running? || bridge_process_alive?

      exe = exe_path
      rev30_log("launch request | exe=#{exe} | exists=#{File.file?(exe)}")

      if File.file?(exe)
        begin
          # Windows: explicit argv[0] form avoids path/space ambiguity.
          pid = Process.spawn([exe, 'DroneBridge'], chdir: File.dirname(exe), out: File::NULL, err: File::NULL)
          @pid = pid
          DroneFlightRig::Rev34Runtime.track(pid) if defined?(DroneFlightRig::Rev34Runtime)
          rev30_log("DroneBridge.exe started pid=#{pid}")
          return true
        rescue StandardError => e
          rev30_log("EXE launch failed #{e.class}: #{e.message}")
          puts "[Drone][Rev33 Bridge EXE] #{e.class}: #{e.message}"
        end
      end

      # Development fallback only; release RBZ uses bundled EXE.
      py_source = rev30_bridge_source
      if File.file?(py_source)
        ['py', 'python'].each do |launcher|
          begin
            pid = Process.spawn(launcher, py_source, chdir: File.dirname(py_source), out: File::NULL, err: File::NULL)
            @pid = pid
            DroneFlightRig::Rev34Runtime.track(pid) if defined?(DroneFlightRig::Rev34Runtime)
            rev30_log("#{launcher} bridge started pid=#{pid}")
            return true
          rescue StandardError => e
            rev30_log("#{launcher} fallback failed #{e.class}: #{e.message}")
          end
        end
      end

      false
    end

    def self.rev30_ensure_started
      @rev30_attempts = 0

      if @rev30_retry_timer
        begin
          UI.stop_timer(@rev30_retry_timer)
        rescue StandardError
        end
      end

      rev30_start_once

      @rev30_retry_timer =
        UI.start_timer(
          0.75,
          true
        ) do
          if rev30_running?
            begin
              UI.stop_timer(@rev30_retry_timer)
            rescue StandardError
            end

            @rev30_retry_timer = nil

            Sketchup.status_text =
              'OMNIFLY | Gamepad Bridge hazır.'

            next
          end

          @rev30_attempts += 1

          if @rev30_attempts >= @rev30_max_attempts
            begin
              UI.stop_timer(@rev30_retry_timer)
            rescue StandardError
            end

            @rev30_retry_timer = nil

            Sketchup.status_text =
              'OMNIFLY | Gamepad Bridge bulunamadı. Kontrolcü panelini açarak tanılamayı kontrol et.'

            next
          end

          rev30_start_once if
            (@rev30_attempts % 2).zero?
        end
    end
  end

  module BridgeLauncher
    def self.rev36_stop
      if @rev30_retry_timer
        UI.stop_timer(@rev30_retry_timer) rescue nil
        @rev30_retry_timer = nil
      end
      if @pid && @pid.to_i > 0
        Process.kill('KILL', @pid.to_i) rescue nil
      end
      @pid = nil
      DroneFlightRig::Receiver.reset rescue nil
      DroneFlightRig::Receiver.rev25_clear_raw_state
      true
    end

    def self.rev36_stop_if_idle
      controller = DroneFlightRig.instance_variable_get(:@flight_controller) rescue nil
      panel_open = DroneFlightRig::ControllerProfile.instance_variable_get(:@dialog) rescue nil
      panel_open = panel_open && panel_open.visible?
      flying = controller && controller.running
      rev36_stop unless flying || panel_open
    end
  end

  module ToolHelpRev33
    @dialog = nil

    HELP = {
      'Drone Uçuşu' => {
        desc: 'Drone uçuş modunu başlatır veya durdurur.',
        mapping: nil
      },
      'Odak Kilidi' => {
        desc: 'Seçili modeli sinematik odak hedefi yapar veya mevcut odağı açıp kapatır.',
        mapping: 'focus'
      },
      'Rota Kaydı' => {
        desc: 'Drone/Walk hareketini rota olarak kaydetmeye başlar veya bitirir.',
        mapping: 'route'
      },
      'Auto Cinematic' => {
        desc: 'Odaklanan yapıya göre otomatik sinematik rota ve render Scene’leri üretir.',
        mapping: nil
      },
      'Pürüzsüz Önizleme' => {
        desc: 'Son rotayı sürekli kamera hareketiyle oynatır. Oynarken düğmeye tekrar basınca durur.',
        mapping: nil
      },
      'Rotaları Temizle' => {
        desc: 'Drone FPV tarafından oluşturulan rota çizgilerini ve Scene’leri temizler.',
        mapping: nil
      },
      'Scene Kaydet' => {
        desc: 'Mevcut kamera konumunu SketchUp Scene olarak kaydeder.',
        mapping: 'scene'
      },
      '4K Fotoğraf' => {
        desc: 'Mevcut kameradan seçtiğin kalitede (en çok 3840×2160) görüntü kaydeder.',
        mapping: 'snapshot'
      },
      'Orijine Dön' => {
        desc: 'Kamerayı Drone FPV başlangıç konumuna döndürür.',
        mapping: 'reset'
      },
      '360 Kamera' => {
        desc: 'Zeminde seçilen noktaya otomatik olarak +165 cm 360 kamera yerleştirir.',
        mapping: nil
      },
      '360 PhotoSphere' => {
        desc: 'Seçtiğin kalitede (4096×2048 – 8192×4096) PhotoSphere üretir.',
        mapping: nil
      },
      '360 Görüntüleyici' => {
        desc: 'JPG/JPEG/JFIF, PNG, WebP, BMP, GIF, TIFF ve HEIC/HEIF PhotoSphere dosyalarını etkileşimli 360 görünümde açar.',
        mapping: nil
      },
      'Kontrolcü Düzeni' => {
        desc: 'Gamepad’i canlı test eder ve marka/modelden bağımsız tuş-eksen eşlemesi yapar.',
        mapping: nil
      },
      'Ayarlar' => {
        desc: 'Drone ve yürüyüş hareket hassasiyetlerini düzenler.',
        mapping: nil
      }
    }.freeze

    LABELS = {
      'button_1' => 'Tuş 1 / A',
      'button_2' => 'Tuş 2 / B',
      'button_3' => 'Tuş 3 / X',
      'button_4' => 'Tuş 4 / Y',
      'button_5' => 'L1',
      'button_6' => 'R1',
      'button_7' => 'L2',
      'button_8' => 'R2',
      'dpad_up' => 'D-Pad ↑',
      'dpad_down' => 'D-Pad ↓',
      'dpad_left' => 'D-Pad ←',
      'dpad_right' => 'D-Pad →',
      'none' => 'Atanmamış'
    }.freeze

    def self.mapping_label(key)
      return '—' unless key

      map =
        DroneFlightRig::ControllerProfile.read

      physical =
        map[key].to_s

      LABELS[physical] ||
        physical.sub(
          'button_',
          'Tuş '
        )
    rescue StandardError
      '—'
    end

    def self.html
      cards =
        HELP.map do |name, info|
          key =
            info[:mapping]

          trigger =
            key ?
              mapping_label(key) :
              'Toolbar'

          %Q{
            <div class="card">
              <div class="title">#{name}</div>
              <div class="desc">#{info[:desc]}</div>
              <div class="key"><span>Tetikleme</span><strong>#{trigger}</strong></div>
            </div>
          }
        end.join

      <<~HTML
        <!doctype html>
        <html lang="tr">
        <head>
          <meta charset="utf-8">
          <style>
            *{box-sizing:border-box}
            body{
              margin:0;
              font-family:"Segoe UI",Arial,sans-serif;
              background:#0e141b;
              color:#eef2f6;
            }
            .top{
              padding:17px 20px;
              background:#121a23;
              border-bottom:1px solid #283441;
            }
            h1{font-size:18px;margin:0 0 4px}
            .sub{font-size:11px;color:#8997a5}
            .grid{
              display:grid;
              grid-template-columns:repeat(2,minmax(300px,1fr));
              gap:10px;
              padding:14px;
            }
            .card{
              background:#18212b;
              border:1px solid #2b3948;
              border-radius:9px;
              padding:13px;
            }
            .title{font-size:14px;font-weight:700;margin-bottom:5px}
            .desc{font-size:12px;line-height:1.45;color:#adb8c4;min-height:35px}
            .key{
              margin-top:10px;
              display:flex;
              justify-content:space-between;
              align-items:center;
              border-top:1px solid #293541;
              padding-top:8px;
              font-size:11px;
              color:#8694a2;
            }
            .key strong{
              color:#62bdf3;
              background:#102433;
              border:1px solid #235272;
              border-radius:5px;
              padding:4px 7px;
            }
          </style>
        </head>
        <body>
          <div class="top">
            <h1>Drone FPV • Araç Rehberi</h1>
            <div class="sub">Gamepad tuşları mevcut Kontrolcü Düzeni profilinden canlı okunur.</div>
          </div>
          <div class="grid">#{cards}</div>
        </body>
        </html>
      HTML
    end

    def self.open
      if @dialog &&
         @dialog.visible?

        @dialog.set_html(html)
        @dialog.bring_to_front
        return
      end

      @dialog =
        UI::HtmlDialog.new(
          dialog_title: 'OmniFly - Araç Rehberi',
          preferences_key: 'DroneFPVToolHelpRev33',
          scrollable: true,
          resizable: true,
          width: 780,
          height: 650,
          min_width: 620,
          min_height: 480,
          style: UI::HtmlDialog::STYLE_DIALOG
        )

      @dialog.set_html(html)

      @dialog.set_on_closed {
        @dialog = nil
      }

      @dialog.show
    end
  end
end

# Rev36: no global UDP polling and no automatic Bridge launch.


# ============================================================================
# REV33 - BRIDGE HEARTBEAT AWARENESS
# ============================================================================
module DroneFlightRig
  module BridgeLauncher
    def self.rev31_bridge_alive?
      raw = DroneFlightRig::Receiver.rev25_raw_state rescue nil
      raw && raw.is_a?(Hash) && raw['bridge_alive'] == true
    end

    def self.rev31_gamepad_connected?
      raw = DroneFlightRig::Receiver.rev25_raw_state rescue nil
      raw && raw.is_a?(Hash) && raw['connected'] == true
    end

    def self.rev30_running?
      rev31_bridge_alive?
    end
  end

  module Receiver
    class << self
      unless method_defined?(:rev31_heartbeat_source_get_data)
        alias_method :rev31_heartbeat_source_get_data, :get_data
      end

      def get_data
        data = rev31_heartbeat_source_get_data
        return nil if data && data['connected'] == false
        data
      end
    end
  end
end

# Rev36: status polling exists only while Drone mode or the Gamepad test panel is active.


# ============================================================================
# REV34 - RELEASE HARDENING / PROCESS LIFECYCLE / CRASH LOG
# ============================================================================
module DroneFlightRig
  module Rev34Runtime
    LOG_PATH = File.join(ENV['TEMP'] || Dir.tmpdir, 'OmniFly_crash.log').freeze
    @children = []

    def self.track(pid)
      @children << pid.to_i if pid && pid.to_i > 0
      pid
    end

    # Biten süreç kapanışta tekrar öldürülmesin (PID yeniden kullanılabilir).
    def self.untrack(pid)
      @children.delete(pid.to_i)
    end

    def self.log(error, where = 'runtime')
      File.open(LOG_PATH, 'a:utf-8') do |f|
        f.puts("[#{Time.now}] #{where}: #{error.class}: #{error.message}")
        f.puts(Array(error.backtrace).join("\n"))
        f.puts('-' * 72)
      end
    rescue StandardError
    end

    def self.shutdown
      DroneFlightRig::SmoothRoutePreview.stop rescue nil
      DroneFlightRig::PhotoSphere.abort_capture rescue nil
      DroneFlightRig::CrashWatch.finish rescue nil
      DroneFlightRig::BridgeLauncher.rev36_stop rescue nil
      DroneFlightRig::PhotoSphere.cleanup_viewer_temp rescue nil
      @children.uniq.each do |pid|
        begin
          Process.kill('KILL', pid)
        rescue StandardError
        end
      end
      @children.clear
    end

    class AppObserver < Sketchup::AppObserver
      def onQuit
        DroneFlightRig::Rev34Runtime.shutdown
      end
    end
  end
end
unless defined?(DroneFlightRig::APP_OBSERVER)
  DroneFlightRig::APP_OBSERVER = DroneFlightRig::Rev34Runtime::AppObserver.new
  Sketchup.add_observer(DroneFlightRig::APP_OBSERVER)
end

module DroneFlightRig
  module Rev34Safety
    KEY = 'DroneFPVRev34'.freeze
    def self.orbit_scale
      Sketchup.read_default(KEY, 'orbit_scale', 100).to_i.clamp(70,130)
    end
    def self.configure
      result = UI.inputbox(['Yörünge mesafesi (%)'], [orbit_scale], ['70|80|90|100|110|120|130'], 'OmniFly - Yörünge Güvenliği')
      return unless result
      Sketchup.write_default(KEY, 'orbit_scale', result[0].to_i.clamp(70,130))
      Sketchup.status_text = "🛡 Yörünge güvenlik ölçeği: %#{orbit_scale}"
    end
    def self.export_log
      src=DroneFlightRig::Rev34Runtime::LOG_PATH
      unless File.file?(src)
        UI.messagebox('Henüz crash.log oluşmadı.')
        return
      end
      dst=UI.savepanel('crash.log dışa aktar', nil, 'OmniFly_crash.log')
      FileUtils.cp(src,dst) if dst
    rescue StandardError => e
      UI.messagebox(e.message)
    end
  end
end

unless defined?(DroneFlightRig::MENU_LOADED)
  DroneFlightRig::MENU_LOADED = true
  DroneFlightRig::Performance.print_report
end

# Rev36.2: kilit ve çökme koruması en son yüklenir.
require File.join(File.dirname(__FILE__), 'omnifly_guard')
