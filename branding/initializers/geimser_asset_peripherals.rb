require 'base64'
require 'json'
require 'open3'

# Pantallas, perifericos e impresoras de un equipo. MeshCentral no los guarda en
# su ficha de hardware, asi que se consultan al agente del equipo con un script
# que solo lee informacion de Windows. Se consulta un equipo a la vez, cuando
# alguien abre su detalle, y la ultima respuesta queda guardada para mostrarla
# aunque el equipo este apagado.
class GeimserAssetPeripherals
  TABLE = :geimser_asset_peripherals
  SCRIPT_PATH = '/opt/zammad/contrib/geimser/geimser_peripherals.ps1'
  FRESH_FOR = 12.hours
  QUERY_TIMEOUT = 75
  RUNNING_FOR = 90.seconds
  ERROR_FOR = 2.minutes
  REPLY_PATTERN = %r{GEIMSER-INI:([A-Za-z0-9+/=]+):GEIMSER-FIN}

  DEVICE_TYPES = {
    'Keyboard'        => 'Teclado',
    'Mouse'           => 'Mouse',
    'Camera'          => 'Cámara',
    'Image'           => 'Escáner o cámara',
    'Biometric'       => 'Lector biométrico',
    'SmartCardReader' => 'Lector de tarjetas',
    'WPD'             => 'Dispositivo portátil',
    'DiskDrive'       => 'Disco USB',
    'Bluetooth'       => 'Bluetooth emparejado',
  }.freeze
  # Codigos VideoOutputTechnology de Windows.
  CONNECTIONS = {
    0 => 'VGA', 4 => 'DVI', 5 => 'HDMI', 6 => 'Integrada', 10 => 'DisplayPort', 11 => 'Integrada',
    15 => 'Inalámbrica', 2_147_483_648 => 'Integrada'
  }.freeze
  MONITOR_MAKERS = {
    'ACR' => 'Acer', 'AOC' => 'AOC', 'APP' => 'Apple', 'AUS' => 'ASUS', 'BNQ' => 'BenQ', 'DEL' => 'Dell',
    'GSM' => 'LG', 'HPN' => 'HP', 'HWP' => 'HP', 'LEN' => 'Lenovo', 'PHL' => 'Philips', 'SAM' => 'Samsung',
    'SNY' => 'Sony', 'VSC' => 'ViewSonic', 'XMI' => 'Xiaomi'
  }.freeze

  class Record < ActiveRecord::Base
    self.table_name = 'geimser_asset_peripherals'
  end

  class << self
    # Lo guardado, sin consultar al equipo.
    def state(asset)
      ensure_table
      record = Record.find_by(mesh_node_id: asset.mesh_node_id)
      stored = record ? JSON.parse(record.data) : {}
      running = Rails.cache.read(running_key(asset)).present?

      {
        status:       running ? 'running' : 'idle',
        online:       asset.status == 'online',
        supported:    windows?(asset),
        error:        running ? nil : Rails.cache.read(error_key(asset)),
        collected_at: record&.collected_at&.iso8601,
        monitors:     stored['monitors'] || [],
        devices:      stored['devices'] || [],
        printers:     stored['printers'] || [],
      }
    end

    # Consulta al equipo en segundo plano si lo guardado falta o es antiguo.
    def request_refresh(asset, force: false)
      ensure_table
      return if asset.status != 'online' || !windows?(asset)

      unless force
        collected_at = Record.where(mesh_node_id: asset.mesh_node_id).pick(:collected_at)
        return if collected_at.present? && collected_at > FRESH_FOR.ago
        return if Rails.cache.read(error_key(asset)).present?
      end
      # Una sola consulta por equipo a la vez.
      return unless Rails.cache.write(running_key(asset), true, expires_in: RUNNING_FOR, unless_exist: true)

      Rails.cache.delete(error_key(asset))
      Thread.new do
        Rails.application.executor.wrap { collect(asset) }
      ensure
        Rails.cache.delete(running_key(asset))
      end
      true
    end

    def collect(asset)
      data = normalize(query(asset))
      record = Record.find_or_initialize_by(mesh_node_id: asset.mesh_node_id)
      record.update!(data: data.to_json, collected_at: Time.now.utc)
    rescue StandardError => e
      Rails.logger.warn("Geimser peripherals: #{asset.name}: #{e.class}: #{e.message}")
      Rails.cache.write(error_key(asset), 'El equipo no respondió la consulta. Intenta de nuevo en unos minutos.', expires_in: ERROR_FOR)
    end

    def query(asset)
      raise 'MeshCtrl no esta configurado' unless GeimserMeshCmdb.meshctrl_configured?

      command = ['timeout', QUERY_TIMEOUT.to_s, ENV.fetch('GEIMSER_MESHCTRL_NODE', 'node'), GeimserMeshCmdb.meshctrl_path,
                 '--url', GeimserMeshCmdb.meshctrl_url, '--loginuser', ENV.fetch('MESH_LOGIN_USER', 'admin')]
      command += ENV['MESH_LOGIN_PASS'].present? ? ['--loginpass', ENV['MESH_LOGIN_PASS']] : ['--loginkey', ENV['MESH_LOGIN_KEY']]
      command += ['runcommand', '--id', GeimserMeshCmdb.meshctrl_node_id(asset.mesh_node_id), '--powershell', '--reply', '--run', script]

      stdout, = Open3.capture3(*command)
      reply = stdout.to_s.b[REPLY_PATTERN, 1]
      raise 'sin respuesta del agente' if reply.nil?

      JSON.parse(Base64.decode64(reply).force_encoding(Encoding::UTF_8).scrub(''))
    end

    # El agente pasa el texto a PowerShell por la entrada estandar: una sola linea.
    def script
      File.readlines(SCRIPT_PATH, chomp: true, encoding: 'UTF-8')
        .map(&:strip).reject { |line| line.empty? || line.start_with?('#') }.join(' ')
    end

    def normalize(payload)
      {
        monitors: rows(payload['monitors']).map { |row| monitor(row) },
        devices:  rows(payload['devices']).filter_map { |row| device(row) }.uniq.sort_by { |row| [row[:type], row[:name]] },
        printers: rows(payload['printers']).filter_map { |row| printer(row) }.uniq,
      }
    end

    def monitor(row)
      connection = CONNECTIONS[row['connection'].to_s.to_i] if row['connection'].present?
      code = text(row['maker'])
      serial = text(row['serial'])
      {
        name:       text(row['name']) || (connection == 'Integrada' ? 'Pantalla del equipo' : 'Pantalla sin nombre'),
        maker:      MONITOR_MAKERS[code] || code,
        serial:     serial.to_s.match?(/\A0*\z/) ? nil : serial,
        year:       row['year'].to_i.positive? ? row['year'].to_i : nil,
        inches:     row['inches'].to_f.positive? ? row['inches'].to_f : nil,
        connection: connection,
      }.compact
    end

    def device(row)
      name = text(row['product']) || text(row['name'])
      return if name.nil?

      type = if row['type'] == 'AudioEndpoint'
               row['id'].to_s.include?('{0.0.1.') ? 'Micrófono' : 'Parlantes o audífonos'
             else
               DEVICE_TYPES[row['type']] || text(row['type'])
             end
      { type: type.to_s, name: name }
    end

    def printer(row)
      name = text(row['name'])
      return if name.nil?

      { name: name, port: text(row['port']), default: row['default'] == true }.compact
    end

    def rows(value)
      Array.wrap(value).grep(Hash)
    end

    def text(value)
      return unless value.is_a?(String) || value.is_a?(Numeric)

      value.to_s.delete("\u0000").squish.truncate(160).presence
    end

    def windows?(asset)
      asset.os_name.to_s.match?(/windows/i)
    end

    def running_key(asset) = "geimser:peripherals:running:#{asset.id}"

    def error_key(asset) = "geimser:peripherals:error:#{asset.id}"

    def ensure_table
      connection = ActiveRecord::Base.connection
      return if connection.table_exists?(TABLE)

      connection.create_table(TABLE) do |table|
        table.string :mesh_node_id, null: false
        table.text :data, null: false
        table.datetime :collected_at, null: false
        table.timestamps null: false
      end
      connection.add_index(TABLE, :mesh_node_id, unique: true, name: 'idx_geimser_asset_peripherals_node')
    end
  end
end
