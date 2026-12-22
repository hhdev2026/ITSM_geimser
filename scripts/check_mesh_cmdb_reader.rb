# Comprueba la lectura incremental de meshcentral.db (GeimserMeshCmdb.devices)
# sin levantar Rails ni tocar la base de datos.
#
#   bundle exec ruby check_mesh_cmdb_reader.rb geimser_mesh_cmdb.rb [meshcentral.db]
#
# Con un meshcentral.db real compara tambien una muestra del final del archivo
# contra la lectura completa y mide tiempo y memoria sobre el archivo entero.
require 'active_support/all'
require 'active_record'
require 'tempfile'

module Rails
  Config = Class.new do
    def to_prepare; end

    def after_initialize; end
  end

  def self.application = Struct.new(:config).new(Config.new)
end

load ARGV.fetch(0)

def use_db(path)
  GeimserMeshCmdb.send(:remove_const, :MESH_DB_PATH)
  GeimserMeshCmdb.const_set(:MESH_DB_PATH, path)
end

def reset_state = GeimserMeshCmdb.instance_variable_set(:@mesh_db_state, nil)

# Lectura de referencia: carga todo el archivo, como lo hacia la version anterior.
def full_read(path)
  rows = File.readlines(path, chomp: true).filter_map do |line|
    JSON.parse(line)
  rescue JSON::ParserError
    nil
  end
  groups = rows.select { |row| row['type'] == 'mesh' }.to_h { |row| [row['_id'], row['name'].presence || row['_id']] }
  sysinfo = rows.select { |row| row['type'] == 'sysinfo' && row['_id'].to_s.start_with?('sinode//') }
    .to_h { |row| [row['_id'].sub('sinode//', 'node//'), row] }
  nodes = {}
  rows.select { |row| row['type'] == 'node' && row['_id'].present? }.each do |row|
    current = nodes[row['_id']] || { '_geimser_seen_times' => [] }
    current['_geimser_seen_online'] = true if row['conn'].to_i.positive?
    current['_geimser_seen_times'] += [row['lastconnect'], row['lastping'], row['firstconnect']]
    nodes[row['_id']] = current.merge(row.compact)
  end
  nodes.values.map { |row| GeimserMeshCmdb.device_from_row(row, groups, sysinfo[row['_id']]) }
end

def comparable(devices)
  devices.map { |device| device.merge(raw: device[:raw].except('_geimser_seen_times')) }.sort_by { |device| device[:mesh_node_id] }
end

def check(label, condition)
  puts "#{condition ? 'OK   ' : 'ERROR'} #{label}"
  exit 1 unless condition
end

def compare(label, path)
  check(label, comparable(GeimserMeshCmdb.devices) == comparable(full_read(path)))
end

def rss_mb = File.read('/proc/self/status')[/VmHWM:\s+(\d+)/, 1].to_i / 1024

Tempfile.create('mesh') do |file|
  now = (Time.now.to_f * 1000).to_i
  add = ->(row) { file.write("#{row.to_json}\n") && file.flush }
  use_db(file.path)

  add.call(_id: 'mesh//g1', type: 'mesh', name: 'Piso 1')
  add.call(_id: 'node//a', type: 'node', meshid: 'mesh//g1', name: 'KREA-P1', lastconnect: now - 90_000_000)
  add.call(_id: 'sinode//a', type: 'sysinfo', system: { Name: 'VIEJO' }, time: now - 90_000_000)
  file.write("linea invalida \xFF\n")
  add.call(_id: 'node//b', type: 'node', meshid: 'mesh//g1', name: 'Muñoz', conn: 1)
  compare('lectura inicial', file.path)

  add.call(_id: 'node//a', type: 'node', meshid: 'mesh//g1', name: 'KREA-P2', lastconnect: now)
  add.call(_id: 'sinode//a', type: 'sysinfo', system: { Name: 'NUEVO' }, time: now)
  compare('solo lo agregado', file.path)

  file.write('{"_id":"node//c","type":"node",')
  file.flush
  check('linea a medio escribir', GeimserMeshCmdb.devices.length == 2)
  file.write("\"name\":\"C\"}\n")
  file.flush
  compare('linea completada despues', file.path)

  file.truncate(0)
  file.rewind
  add.call(_id: 'node//z', type: 'node', name: 'Z')
  compare('archivo compactado', file.path)
end

if ARGV[1]
  Tempfile.create('muestra') do |sample|
    sample.binmode
    File.open(ARGV[1], 'rb') do |db|
      db.seek([db.size - 8_000_000, 0].max)
      db.gets
      IO.copy_stream(db, sample)
    end
    sample.flush
    # Fuera la ultima linea si MeshCentral la estaba escribiendo.
    sample.truncate(File.binread(sample.path).rindex("\n") + 1)
    use_db(sample.path)
    reset_state
    compare('muestra real de 8 MB', sample.path)
  end
  GC.start

  use_db(ARGV[1])
  reset_state
  2.times do |index|
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    count = GeimserMeshCmdb.devices.length
    seconds = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)
    puts "lectura #{index + 1}: #{count} equipos en #{seconds}s, memoria maxima #{rss_mb} MB"
  end
end
