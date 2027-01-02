# encoding: UTF-8
# OmniFly - donanım algılama ve performans profilleri (Rev36.1)
require 'json'
require 'fileutils'
require 'etc'

module DroneFlightRig
  module Performance
    PROFILES = {
      'low' => {
        label: 'Düşük', timer_hz: 30, physics_hz: 60, max_substeps: 6,
        snapshot: [1920, 1080], pano: [4096, 2048], face: 1024, band: 64,
        viewer_max: 4096, face_limit: 250_000,
        capture_delay: 0.35, antialias: false
      },
      'medium' => {
        label: 'Orta', timer_hz: 45, physics_hz: 90, max_substeps: 8,
        snapshot: [2560, 1440], pano: [6144, 3072], face: 1536, band: 96,
        viewer_max: 4096, face_limit: 700_000,
        capture_delay: 0.20, antialias: true
      },
      'high' => {
        label: 'Yüksek', timer_hz: 60, physics_hz: 120, max_substeps: 12,
        snapshot: [3840, 2160], pano: [8192, 4096], face: 2048, band: 128,
        viewer_max: 8192, face_limit: 1_500_000,
        capture_delay: 0.10, antialias: true
      }
    }.freeze

    ORDER = %w[low medium high].freeze
    MODE_LABELS = ['Otomatik', 'Düşük', 'Orta', 'Yüksek'].freeze
    MODE_KEYS = %w[auto low medium high].freeze

    @error_times = {}

    # Eski mobil / giriş seviyesi ekran kartları: DX12 motorunda ağır render riskli.
    WEAK_GPU = /\b[6-9][1-4]0M\b|\bMX\s?\d{3}\b|\bGT\s?[4-7]\d0\b|HD Graphics(?! P)/i

    # ---------------- dosya / log ----------------
    def self.data_dir
      base = ENV['APPDATA']
      base = Dir.home if base.nil? || base.empty?
      dir = File.join(base.tr('\\', '/'), 'OmniFly')
      FileUtils.mkdir_p(dir)
      dir
    end

    def self.load_json(name)
      path = File.join(data_dir, name)
      return {} unless File.file?(path)
      data = JSON.parse(File.read(path, encoding: 'UTF-8'))
      data.is_a?(Hash) ? data : {}
    rescue StandardError => e
      log_once("load_#{name}", e)
      {}
    end

    def self.save_json(name, hash)
      path = File.join(data_dir, name)
      temp = "#{path}.tmp"
      File.open(temp, 'w:UTF-8') { |f| f.write(JSON.pretty_generate(hash)) }
      File.rename(temp, path)
      true
    rescue StandardError => e
      log_once("save_#{name}", e)
      false
    end

    # Aynı hata zamanlayıcı içinde konsolu doldurmasın: 5 sn'de bir yazılır.
    def self.log_once(key, error)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if @error_times[key] && now - @error_times[key] < 5.0
      @error_times[key] = now
      puts "[OmniFly][#{key}] #{error.class}: #{error.message}"
      puts Array(error.backtrace).first(5).join("\n")
    end

    # ---------------- donanım ----------------
    def self.memory_status
      require 'fiddle'
      kernel = Fiddle.dlopen('kernel32')
      function = Fiddle::Function.new(
        kernel['GlobalMemoryStatusEx'], [Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT
      )
      buffer = ([64, 0].pack('L<L<') + ("\0".b * 56)).b
      return {} if function.call(buffer) == 0
      values = buffer.unpack('L<L<Q<7')
      { total_gb: values[2] / 1024.0**3, free_gb: values[3] / 1024.0**3 }
    rescue StandardError, LoadError
      {}
    end

    def self.gpu_info
      require 'win32/registry'
      base = 'SYSTEM\\CurrentControlSet\\Control\\Class\\' \
             '{4d36e968-e325-11ce-bfc1-08002be10318}'
      found = []
      16.times do |i|
        begin
          Win32::Registry::HKEY_LOCAL_MACHINE.open("#{base}\\#{format('%04d', i)}") do |key|
            name = key['DriverDesc'].to_s
            bytes = registry_memory(key, 'HardwareInformation.qwMemorySize') ||
                    registry_memory(key, 'HardwareInformation.MemorySize')
            found << { name: name, vram_gb: bytes && bytes / 1024.0**3 }
          end
        rescue StandardError
          next
        end
      end
      found.max_by { |g| g[:vram_gb].to_f } || {}
    rescue StandardError, LoadError
      {}
    end

    def self.registry_memory(key, value_name)
      data = key.read(value_name)[1]
      return data if data.is_a?(Integer)
      return nil unless data.is_a?(String) && data.bytesize >= 4
      data.bytesize >= 8 ? data.unpack1('Q<') : data.unpack1('L<')
    rescue StandardError
      nil
    end

    def self.hardware
      @hardware ||= begin
        memory = memory_status
        gpu = gpu_info
        name = gpu[:name].to_s
        integrated = !!(name =~ /intel.*(uhd|hd graphics|iris)|radeon(\(tm\))? graphics|vega \d+ graphics/i)
        {
          threads: (Etc.nprocessors rescue 2),
          ram_gb: memory[:total_gb],
          gpu: name.empty? ? nil : name,
          vram_gb: gpu[:vram_gb],
          integrated: integrated,
          weak_gpu: weak_gpu?(name, gpu[:vram_gb])
        }
      end
    end

    def self.weak_gpu?(name, vram_gb)
      !!(name.to_s =~ WEAK_GPU) || (!vram_gb.nil? && vram_gb > 0 && vram_gb < 2.5)
    end

    # Bilinmeyen donanımda güvenli tarafta kalınır.
    def self.hardware_level
      @hardware_level ||= begin
        hw = hardware
        ram = hw[:ram_gb]
        if ram.nil? || ram < 7.0 || hw[:threads] <= 2 || hw[:weak_gpu] ||
           (hw[:integrated] && ram < 12.0)
          'low'
        elsif ram >= 15.0 && hw[:threads] >= 8 && !hw[:integrated] && hw[:vram_gb].to_f >= 3.8
          'high'
        else
          'medium'
        end
      end
    end

    # ---------------- çökme sonrası güvenli mod ----------------
    def self.state
      @state ||= load_json('performance.json')
    end

    def self.store(changes)
      @state = state.merge(changes).reject { |_k, v| v.nil? }
      save_json('performance.json', @state)
    end

    def self.cap
      value = state['safe_cap']
      ORDER.include?(value) ? value : nil
    end

    def self.lower(a, b)
      b && rank(b) < rank(a) ? b : a
    end

    def self.recommended
      lower(hardware_level, cap)
    end

    def self.skip_lighting?
      state['skip_lighting'] == true
    end

    def self.record_crash(data)
      changes = { 'last_crash' => "#{data['op']} / #{data['step']}" }
      # Yalnız ekran kartını zorlayan işlemler profili düşürür.
      if ['360', 'Fotoğraf'].include?(data['op'])
        level = ORDER.include?(data['level']) ? data['level'] : recommended
        changes['safe_cap'] = lower(ORDER[[rank(level) - 1, 0].max], cap)
      end
      changes['skip_lighting'] = true if data['step'].to_s.start_with?('sahne')
      store(changes)
    end

    def self.reset_safe_mode
      store('safe_cap' => nil, 'skip_lighting' => nil, 'last_crash' => nil)
    end

    # ---------------- profil seçimi ----------------
    def self.mode
      @mode ||= begin
        value = state['mode'].to_s
        MODE_KEYS.include?(value) ? value : 'auto'
      end
    end

    def self.mode=(value)
      @mode = MODE_KEYS.include?(value) ? value : 'auto'
      store('mode' => @mode)
    end

    def self.active_level
      mode == 'auto' ? recommended : lower(mode, cap)
    end

    def self.spec(level = active_level)
      PROFILES[level] || PROFILES['low']
    end

    def self.rank(level)
      ORDER.index(level) || 0
    end

    # Onay sorulamayan yerler (gamepad) için: önerilen seviyeyi asla aşmaz.
    def self.safe_level
      rank(active_level) < rank(recommended) ? active_level : recommended
    end

    def self.timer_interval
      1.0 / spec[:timer_hz]
    end

    def self.physics_step_size
      1.0 / spec[:physics_hz]
    end

    def self.max_substeps
      spec[:max_substeps]
    end

    # ---------------- ağır işlem kontrolü ----------------
    def self.pano_ram_mb(level)
      s = spec(level)
      width, height = s[:pano]
      bytes = 14 * s[:face]**2 * 3 + width * height * 3 + width * s[:band] * 170
      (bytes / 1024.0**2).round + 200
    end

    def self.warnings(level, kind)
      list = []
      if state['last_crash']
        list << "Daha önce SketchUp şu adımda kapandı: #{state['last_crash']}. " \
                'Tercihler > Graphics bölümünden Classic motoru denemen önerilir.'
      end
      if rank(level) > rank(recommended)
        list << "Seçilen kalite bu bilgisayar için önerilenden (#{spec(recommended)[:label]}) yüksek."
      end

      free = memory_status[:free_gb]
      need = kind == :pano ? pano_ram_mb(level) : 300
      if free && free * 1024 < need * 1.5
        list << format('Boş RAM az: %.1f GB (işlem yaklaşık %d MB ister).', free, need)
      end

      model = Sketchup.active_model
      faces = model.respond_to?(:number_faces) ? model.number_faces : nil
      if faces && faces > spec(recommended)[:face_limit]
        list << "Model ağır: #{faces} yüzey. SketchUp bir süre yanıt vermeyebilir."
      end
      list
    end

    # Kalite sorar, gerekiyorsa uyarır. İptalde nil döner.
    def self.choose_level(kind, title)
      labels = ORDER.map do |key|
        width, height = PROFILES[key][kind]
        "#{PROFILES[key][:label]} - #{width}x#{height}"
      end
      default = safe_level
      result = UI.inputbox(
        ["Kalite (önerilen: #{spec(recommended)[:label]})"],
        [labels[rank(default)]], [labels.join('|')], title
      )
      return nil unless result

      level = ORDER[labels.index(result[0]) || rank(default)]
      list = warnings(level, kind)
      unless list.empty?
        text = "AĞIR İŞLEM UYARISI\n\n- #{list.join("\n- ")}\n\nDevam edilsin mi?"
        return nil unless UI.messagebox(text, MB_YESNO) == IDYES
      end
      level
    end

    # ---------------- rapor / ayar penceresi ----------------
    def self.report
      hw = hardware
      s = spec
      gb = ->(v) { v ? format('%.1f GB', v) : 'bilinmiyor' }
      [
        "CPU: #{hw[:threads]} iş parçacığı | RAM: #{gb.call(hw[:ram_gb])} " \
        "(boş #{gb.call(memory_status[:free_gb])})",
        "GPU: #{hw[:gpu] || 'bilinmiyor'} | VRAM: #{gb.call(hw[:vram_gb])}" \
        "#{hw[:integrated] ? ' (tümleşik)' : ''}",
        "Profil: #{s[:label]} (#{mode == 'auto' ? 'otomatik' : 'elle'})" \
        "#{cap ? ' [güvenli mod]' : ''} | " \
        "önerilen: #{spec(recommended)[:label]}",
        "Uçuş: #{s[:timer_hz]} Hz | fizik: #{s[:physics_hz]} Hz | " \
        "fotoğraf: #{s[:snapshot].join('x')} | 360: #{s[:pano].join('x')} " \
        "(yaklaşık #{pano_ram_mb(active_level)} MB)"
      ]
    end

    def self.print_report
      report.each { |line| puts "[OmniFly][Performans] #{line}" }
      true
    end

    def self.open_dialog
      result = UI.inputbox(
        ['Performans profili'], [MODE_LABELS[MODE_KEYS.index(mode)]],
        [MODE_LABELS.join('|')], 'OmniFly - Performans'
      )
      return unless result

      key = MODE_KEYS[MODE_LABELS.index(result[0]) || 0]
      if key != 'auto' && rank(key) > rank(recommended)
        text = 'Bu profil bilgisayarın için önerilenden ağır. Takılma veya ' \
               'bellek sorunu olabilir. Yine de kullanılsın mı?'
        return unless UI.messagebox(text, MB_YESNO) == IDYES
      end

      # Elle yapılan seçim güvenli mod sınırını kaldırır.
      reset_safe_mode if key != 'auto'
      self.mode = key
      print_report
      UI.messagebox(report.join("\n") + "\n\nUçuş açıksa durdurup yeniden başlat.")
    end
  end
end
