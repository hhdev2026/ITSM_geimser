require 'json'
require 'open3'
require 'uri'
require 'timeout'

class GeimserMeshCmdb
  MESH_DB_PATH = '/opt/meshcentral/meshcentral-data/meshcentral.db'
  REMOTE_ASSETS_TABLE = :geimser_remote_assets
  OBJECT_TYPE_ID = '9001'
  LIVE_NETWORK_CACHE_TTL = 10.minutes
  LIVE_NETWORK_PARALLELISM = 8
  LIVE_NETWORK_REFRESH_PERIOD = 1.minute
  MESH_DB_MUTEX = Mutex.new
  SYSINFO_ID_PATTERN = %r{"_id":"sinode//([^"]+)"}n

  class RemoteAsset < ActiveRecord::Base
    self.table_name = 'geimser_remote_assets'
  end

  class << self
    def sync
      ensure_table

      device_rows = devices
      existing_by_node = RemoteAsset.where(mesh_node_id: device_rows.map { |device| device[:mesh_node_id] })
        .index_by(&:mesh_node_id)

      records = device_rows.map do |device|
        record = existing_by_node[device[:mesh_node_id]] || RemoteAsset.new(mesh_node_id: device[:mesh_node_id])
        cached_network = cached_live_network(record)
        resolved_ip = device[:ip_address].presence || live_network_ipv4(cached_network)

        record.assign_attributes(
          mesh_group_id: device[:mesh_group_id],
          group_name: device[:group_name],
          name: device[:name],
          hostname: device[:hostname],
          os_name: device[:os_name],
          ip_address: resolved_ip,
          status: device[:status],
          last_seen_at: device[:last_seen_at],
          session_url: mesh_login_path_for(device[:mesh_node_id]),
          raw: device[:raw].merge('live_network' => cached_network).to_json,
        )
        # The map is polled regularly. Avoid one database write per asset when
        # MeshCentral has not reported an actual change.
        record.save! if record.new_record? || record.changed?
        record
      end

      reconcile_replaced_agent_assignments!
      assign_seats_from_asset_names!

      RemoteAsset.order(Arel.sql("CASE WHEN status = 'online' THEN 0 ELSE 1 END"), :group_name, :name).to_a
    end

    # Option lists are refreshed from the already synchronized local cache.
    # The map refresh performs the MeshCentral synchronization, so repeating it
    # for both selects only adds latency and concurrent database work.
    def cached_records
      ensure_table
      RemoteAsset.order(Arel.sql("CASE WHEN status = 'online' THEN 0 ELSE 1 END"), :group_name, :name).to_a
    end

    # Keep the potentially slow MeshCentral network calls out of web requests.
    # Zammad's scheduler refreshes this cache while the map serves the most
    # recent known IPv4 immediately.
    def refresh_live_network_cache!
      records = sync
      refresh_live_network!(records.select { |record| record.status == 'online' })
    end

    def ensure_scheduler!
      Scheduler.create_or_update(
        name:          'Geimser: actualizar IPv4 de activos Mesh',
        method:        'GeimserMeshCmdb.refresh_live_network_cache!',
        period:        LIVE_NETWORK_REFRESH_PERIOD,
        prio:          0,
        active:        true,
        updated_by_id: 1,
        created_by_id: 1,
      )
    end

    # MeshCentral stores lastaddr in its database, which is often the Docker
    # relay address. Query its getnetworkinfo API for assigned/visible devices
    # and retain the answer briefly so map refreshes do not hammer MeshCentral.
    def refresh_live_network!(records)
      queue = Queue.new
      records.each { |record| queue << record if live_network_stale?(record) }
      return records if queue.empty? || !meshctrl_configured?

      workers = Array.new([LIVE_NETWORK_PARALLELISM, queue.size].min) do
        Thread.new do
          loop do
            record = queue.pop(true)
            network = live_network_for(record)
            next if network.blank?

            raw = JSON.parse(record.raw.presence || '{}')
            raw['live_network'] = network
            ip = live_network_ipv4(network)
            record.update!(raw: raw.to_json, ip_address: ip.presence || record.ip_address, updated_at: Time.now.utc)
          rescue ThreadError
            break
          rescue StandardError
            # An individual offline agent must not prevent the map from loading.
            next
          end
        end
      end
      workers.each(&:join)
      records
    end

    def idoit_object_types
      {
        'result' => [
          {
            'id' => OBJECT_TYPE_ID,
            'title' => 'Equipos MeshCentral',
            'const' => 'GEIMSER_MESH_DEVICE',
            'type_group_title' => 'CMDB Geimser',
            'status' => '2',
          },
        ],
      }
    end

    def idoit_objects(filter = {})
      records = sync
      records = filter_records(records, filter.to_h)

      {
        'result' => records.map { |record| idoit_object(record) },
      }
    end

    def idoit_object(record)
      title = record.name.presence || record.hostname.presence || record.mesh_node_id
      status_title = record.status == 'online' ? 'online' : 'offline'
      {
        'id' => record.id,
        'title' => title,
        'sysid' => record.mesh_node_id,
        'type' => OBJECT_TYPE_ID,
        'type_title' => 'Equipo MeshCentral',
        'type_group_title' => record.group_name.presence || 'Sin grupo',
        'status' => '2',
        'cmdb_status' => record.status == 'online' ? '6' : '5',
        'cmdb_status_title' => status_title,
        'link' => absolute_session_url(record.session_url),
        'hostname' => record.hostname,
        'os' => record.os_name,
        'ip' => record.ip_address,
        'last_seen_at' => record.last_seen_at&.iso8601,
      }
    end

    def mesh_backend_config?(api_token = nil, endpoint = nil)
      config = Setting.get('idoit_config').to_h.with_indifferent_access
      endpoint = endpoint.presence || config[:endpoint]
      token = api_token.presence || config[:api_token]
      endpoint.to_s == 'geimser://meshcentral' && token.present?
    rescue StandardError
      false
    end

    def filter_records(records, filter)
      ids = Array(filter[:ids] || filter['ids']).compact_blank.map(&:to_i)
      records = records.select { |record| ids.include?(record.id) } if ids.present?

      type = filter[:type] || filter['type']
      records = [] if type.present? && type.to_s != OBJECT_TYPE_ID

      query = (filter[:query] || filter['query']).to_s.downcase.strip
      if query.present?
        records = records.select do |record|
          [
            record.name,
            record.hostname,
            record.group_name,
            record.os_name,
            record.ip_address,
            record.mesh_node_id,
          ].compact.join(' ').downcase.include?(query)
        end
      end

      records
    end

    # Reinstalling a Mesh agent generates a new node id. Keep a workstation's
    # assigned seat attached to the replacement agent when its hostname is the
    # same and the previous node is no longer online.
    def reconcile_replaced_agent_assignments!
      return unless defined?(GeimserInventoryWorkspace)
      return unless ActiveRecord::Base.connection.table_exists?(GeimserInventoryWorkspace.table_name)

      online_assets = RemoteAsset.where(status: 'online').where.not(name: [nil, '']).to_a
      now = Time.now.utc

      online_assets.each do |current|
        stale_assets = RemoteAsset.where(status: 'offline')
          .where('LOWER(name) = ?', current.name.to_s.downcase)
          .where.not(id: current.id)

        stale_assets.find_each do |stale|
          GeimserInventoryWorkspace.where(asset_id: stale.id).update_all(asset_id: current.id, updated_at: now)
        end
      end
    end

    # Seats that exist on the inventory map plan (inventory-map-dist/app.js).
    SEAT_NUMBERS_BY_ROOM = {
      'KREA'      => (1..12),
      'HUERFANOS' => (1..8),
      'MERCED'    => (1..32),
    }.freeze
    SEAT_NAME_PATTERN = /\A(KREA|HUERFANOS|MERCED)[-_ ]?(?:P0*(\d{1,2})|(RECEPCION))\z/i

    # A PC named after its seat (for example KREA-P3, KREA_P03 or
    # KREA-RECEPCION, as computer name or Mesh display name) is placed on that
    # seat automatically. The name is the source of truth: it replaces a
    # different PC assigned by hand and is removed from any other seat. The
    # seat's user is kept.
    def seat_code_for_asset(record)
      [record.name, record.hostname].compact_blank.each do |value|
        match = SEAT_NAME_PATTERN.match(value.to_s.strip)
        next if match.nil?

        room = match[1].upcase
        return "#{room}-RECEPCION" if match[3].present? && room == 'KREA'
        next if match[3].present?

        number = match[2].to_i
        return "#{room}-P#{number}" if SEAT_NUMBERS_BY_ROOM.fetch(room).cover?(number)
      end
      nil
    end

    def assign_seats_from_asset_names!
      return unless defined?(GeimserInventoryWorkspace)
      return unless ActiveRecord::Base.connection.table_exists?(GeimserInventoryWorkspace.table_name)

      candidates = RemoteAsset.all.to_a.group_by { |record| seat_code_for_asset(record) }
      candidates.delete(nil)
      return if candidates.empty?

      now = Time.now.utc
      candidates.each do |code, assets|
        # After an agent reinstall both nodes share the name: prefer the one
        # that is online, then the one seen most recently.
        asset = assets.max_by { |record| [record.status == 'online' ? 1 : 0, record.last_seen_at || Time.at(0)] }

        workspace = GeimserInventoryWorkspace.find_or_initialize_by(code: code)
        next if workspace.persisted? && workspace.asset_id == asset.id

        GeimserInventoryWorkspace.where(asset_id: asset.id).where.not(code: code).update_all(asset_id: nil, updated_at: now)
        workspace.update!(asset_id: asset.id)
        Rails.logger.info("Geimser inventory: #{asset.name} asignado al puesto #{code} por nombre")
      end
    rescue StandardError => error
      Rails.logger.warn("Geimser inventory seat auto-assignment skipped: #{error.class}: #{error.message}")
    end

    def ensure_table
      return if ActiveRecord::Base.connection.table_exists?(REMOTE_ASSETS_TABLE)

      ActiveRecord::Base.connection.create_table(REMOTE_ASSETS_TABLE) do |table|
        table.string :mesh_node_id, null: false
        table.string :mesh_group_id
        table.string :group_name
        table.string :name
        table.string :hostname
        table.string :os_name
        table.string :ip_address
        table.string :status
        table.datetime :last_seen_at
        table.string :session_url
        table.text :raw
        table.timestamps null: false
      end

      ActiveRecord::Base.connection.add_index(
        REMOTE_ASSETS_TABLE,
        :mesh_node_id,
        unique: true,
        name: 'idx_geimser_remote_assets_node'
      )
    end

    def devices
      return [] unless File.exist?(MESH_DB_PATH)

      nodes, groups, sysinfo_lines = mesh_db_snapshot
      nodes.map { |id, row| device_from_row(row, groups, parse_mesh_line(sysinfo_lines[id])) }
    end

    # meshcentral.db is an append-only log: every change of a device adds a new
    # full line, so it reaches hundreds of MB while describing a few dozen
    # devices. Loading it whole exhausted the server memory and killed the Rails
    # process. It is read line by line, keeping only the latest state of each
    # device, and later calls only read what was appended since the previous one.
    def mesh_db_snapshot
      MESH_DB_MUTEX.synchronize do
        File.open(MESH_DB_PATH, 'rb') do |file|
          stat = file.stat
          state = @mesh_db_state
          # MeshCentral compacts the log by replacing the file: start over.
          if state.nil? || state[:file_id] != [stat.dev, stat.ino] || stat.size < state[:offset]
            state = { file_id: [stat.dev, stat.ino], offset: 0, nodes: {}, groups: {}, sysinfo_lines: {} }
          end

          file.seek(state[:offset])
          file.each_line do |line|
            # Incomplete last line: MeshCentral is still writing it.
            break unless line.end_with?("\n")

            state[:offset] += line.bytesize
            apply_mesh_db_line(state, line.force_encoding(Encoding::UTF_8))
          end

          @mesh_db_state = state
          [state[:nodes].dup, state[:groups].dup, state[:sysinfo_lines].dup]
        end
      end
    end

    def apply_mesh_db_line(state, line)
      if line.include?('"type":"sysinfo"')
        # Hardware sheets are large: keep the text and parse only the last one.
        node_id = line.b[SYSINFO_ID_PATTERN, 1]
        state[:sysinfo_lines]["node//#{node_id.force_encoding(Encoding::UTF_8)}"] = line if node_id
      elsif line.include?('"type":"node"')
        row = parse_mesh_line(line)
        merge_node_row(state[:nodes], row) if row && row['type'] == 'node' && row['_id'].present?
      elsif line.include?('"type":"mesh"')
        row = parse_mesh_line(line)
        state[:groups][row['_id']] = row['name'].presence || row['_id'] if row && row['type'] == 'mesh'
      end
    end

    def merge_node_row(nodes, row)
      current = nodes[row['_id']] || {}
      seen_times = Array(current['_geimser_seen_times']) + [row['lastconnect'], row['lastping'], row['firstconnect']]
      merged = current.merge(row.compact)
      merged['_geimser_seen_online'] = true if row['conn'].to_i.positive?
      # Only the most recent time is used; keeping them all grew without limit.
      merged['_geimser_seen_times'] = [seen_times.select { |value| time(value) }.max_by { |value| time(value) }].compact
      nodes[row['_id']] = merged
    end

    def parse_mesh_line(line)
      return if line.nil?

      JSON.parse(line)
    rescue JSON::ParserError
      nil
    end

    def device_from_row(row, groups, sysinfo)
      node_id = row['_id'].to_s
      mesh_group_id = row['meshid'].to_s.presence
      system = sysinfo.to_h['system'].to_h
      last_seen = last_seen(row, sysinfo)
      name = row['rname'].presence || row['name'].presence || row['host'].presence || node_id.split('/').last

      {
        mesh_node_id: node_id,
        mesh_group_id: mesh_group_id,
        group_name: groups[mesh_group_id] || 'Sin grupo',
        name: name,
        hostname: row['host'].presence || row['name'].presence || system['Name'].presence || row['rname'].presence,
        os_name: os_name(row, sysinfo),
        ip_address: ip_address(row, sysinfo),
        status: online?(row, last_seen) ? 'online' : 'offline',
        last_seen_at: last_seen,
        raw: row.merge('sysinfo' => sysinfo),
      }
    end

    def online?(row, last_seen)
      return true if row['_geimser_seen_online']
      return true if row['conn'].to_i.positive?

      last_seen.present? && last_seen >= 15.minutes.ago
    end

    def last_seen(row, sysinfo)
      [
        row['lastconnect'],
        row['lastping'],
        row['firstconnect'],
        *Array(row['_geimser_seen_times']),
        sysinfo.to_h['time'],
      ].filter_map { |value| time(value) }.max
    end

    def os_name(row, sysinfo)
      osinfo = sysinfo.to_h['osinfo'].to_h
      [
        row['osdesc'].presence,
        [osinfo['Caption'].presence, osinfo['Version'].presence, osinfo['BuildNumber'].presence].compact_blank.join(' - ').presence,
        row.dig('agent', 'osdesc').presence,
        row.dig('agent', 'caps').to_s.presence,
      ].compact_blank.first
    end

    def ip_address(row, sysinfo)
      # MeshCentral's lastaddr is the address it used to reach the agent. Prefer
      # the IPv4 reported by Windows for its network adapter (the ipconfig value).
      agent_ipv4 = network_interface_ipv4_addresses(sysinfo, row)
        .find { |ip| usable_inventory_ip?(ip) }
      return agent_ipv4 if agent_ipv4.present?

      candidates = [
        row['ip'],
        row['addr'],
        row['lastaddr'],
        row['iploc'],
      ]

      candidates.flat_map { |value| extract_ipv4_addresses(value) }
        .find { |ip| usable_inventory_ip?(ip) && !mesh_internal_ipv4?(ip) }
    end

    def cached_live_network(record)
      JSON.parse(record.raw.presence || '{}')['live_network'].to_h
    rescue JSON::ParserError
      {}
    end

    def live_network_stale?(record)
      network = cached_live_network(record)
      fetched_at = Time.zone.parse(network['fetched_at'].to_s)
      network.blank? || fetched_at.blank? || fetched_at < LIVE_NETWORK_CACHE_TTL.ago
    rescue ArgumentError
      true
    end

    def meshctrl_configured?
      meshctrl_path.present? && meshctrl_url.present? && (ENV['MESH_LOGIN_PASS'].present? || ENV['MESH_LOGIN_KEY'].present?)
    end

    def meshctrl_path
      [ENV['GEIMSER_MESHCTRL_PATH'].presence, '/opt/geimser-meshctrl/meshctrl.js']
        .find { |path| path.present? && File.file?(path) }
    end

    def meshctrl_url
      explicit = ENV['GEIMSER_MESHCTRL_URL'].to_s.strip
      return explicit if explicit.present?

      'wss://remoto.geimser.cl'
    end

    # MeshCtrl envia el --id tal cual a MeshCentral. Se conserva el NodeID
    # completo (node/<dominio>/<id>) para no depender de que el servidor lo
    # complete ni del dominio por defecto.
    def meshctrl_node_id(raw_node_id)
      value = raw_node_id.to_s.strip
      return if value.blank?

      value.start_with?('node/') ? value : "node//#{value}"
    end

    def live_network_for(record)
      command = [ENV.fetch('GEIMSER_MESHCTRL_NODE', 'node'), meshctrl_path, '--url', meshctrl_url,
                 '--loginuser', ENV.fetch('MESH_LOGIN_USER', 'admin')]
      command += ENV['MESH_LOGIN_PASS'].present? ? ['--loginpass', ENV['MESH_LOGIN_PASS']] : ['--loginkey', ENV['MESH_LOGIN_KEY']]
      command += ['deviceinfo', '--id', meshctrl_node_id(record.mesh_node_id), '--json']

      stdout, = Timeout.timeout(12) { Open3.capture3(*command) }
      payload = JSON.parse(stdout)
      interfaces = payload['Networking'].to_h
      return {} if interfaces.blank?

      { 'interfaces' => interfaces, 'fetched_at' => Time.now.utc.iso8601 }
    rescue JSON::ParserError, Timeout::Error
      {}
    end

    def live_network_ipv4(network)
      interfaces = network.to_h['interfaces'].to_h.map do |name, interface|
        interface.to_h.merge('name' => name)
      end
      interfaces.sort_by { |interface| virtual_network_interface?(interface) ? 1 : 0 }
        .flat_map { |interface| interface.values }
        .flat_map { |value| extract_ipv4_addresses(value) }
        .find { |ip| usable_inventory_ip?(ip) && !mesh_internal_ipv4?(ip) }
    end

    def network_interface_ipv4_addresses(sysinfo, row = {})
      network_sources = [
        sysinfo.to_h['network'],
        sysinfo,
        row.to_h['network'],
        row,
      ].compact

      interfaces = network_sources.flat_map { |source| network_interfaces(source) }
      interfaces
        .sort_by { |iface| virtual_network_interface?(iface) ? 1 : 0 }
        .flat_map do |iface|
          data = iface.to_h
          [data['ipv4'], data['IPv4'], data['ip'], data['addr'], data['address'], data['addresses'], data['ipAddress']]
            .flat_map { |value| extract_ipv4_addresses(value) }
        end
    end

    def network_interfaces(source)
      data = source.to_h
      candidates = [data['netif'], data['interfaces'], data['networkInterfaces'], data['adapters']]
      candidates.flat_map do |value|
        case value
        when Array then value
        when Hash
          value.key?('ip') || value.key?('ipv4') || value.key?('addr') ? [value] : value.values
        else []
        end
      end.select { |value| value.is_a?(Hash) }
    end

    def virtual_network_interface?(iface)
      label = [iface.to_h['name'], iface.to_h['desc'], iface.to_h['description']].compact.join(' ')
      label.match?(/loopback|virtual|vmware|hyper-v|docker|wsl|vpn|tunnel|teredo|bluetooth/i)
    end

    def extract_ipv4_addresses(value)
      value.to_s.scan(/\b(?:\d{1,3}\.){3}\d{1,3}\b/).select do |ip|
        ip.split('.').all? { |octet| octet.to_i.between?(0, 255) }
      end
    end

    def usable_inventory_ip?(ip)
      ip.present? && ip != '0.0.0.0' && !ip.start_with?('127.') && !ip.start_with?('169.254.')
    end

    # 172.18.0.0/16 is the Docker bridge used by this MeshCentral deployment;
    # it identifies the relay connection, not the workstation's ipconfig IPv4.
    def mesh_internal_ipv4?(ip)
      ip.start_with?('172.18.')
    end

    def time(value)
      return if value.blank?

      numeric = value.to_i
      return if numeric <= 0

      numeric > 99_999_999_999 ? Time.at(numeric / 1000).utc : Time.at(numeric).utc
    rescue StandardError
      nil
    end

    def mesh_login_path_for(node_id)
      next_path = '/'
      node_value = node_id.to_s

      if node_value.present?
        next_path = "/?#{URI.encode_www_form(
          'node' => node_value,
          'gotonode' => node_value.split('/', 3).last,
          'viewmode' => '11',
          'hide' => '0',
          'geimserautoconnect' => '1',
        )}"
      end

      "/geimser/mesh/login?next=#{URI.encode_www_form_component(next_path)}"
    end

    def absolute_session_url(path)
      path = mesh_login_path_for(nil) if path.blank?
      "#{Setting.get('http_type')}://#{Setting.get('fqdn')}#{path}"
    end
  end
end

class GeimserInventoryWorkspace < ActiveRecord::Base
  self.table_name = 'geimser_inventory_workspaces'

  class << self
    def ensure_table
      return if ActiveRecord::Base.connection.table_exists?(table_name)

      ActiveRecord::Base.connection.create_table(table_name) do |table|
        table.string :code, null: false
        table.integer :user_id
        table.integer :asset_id
        table.string :temp_user_name
        table.timestamps null: false
      end

      ActiveRecord::Base.connection.add_index(table_name, :code, unique: true, name: 'idx_geimser_inventory_code')
      ActiveRecord::Base.connection.add_index(table_name, :user_id, name: 'idx_geimser_inventory_user')
      ActiveRecord::Base.connection.add_index(table_name, :asset_id, name: 'idx_geimser_inventory_asset')
    end
  end
end

module GeimserMeshIdoitBridge
  def verify(api_token, endpoint, client_id = nil, verify_ssl: false)
    return GeimserMeshCmdb.idoit_object_types if GeimserMeshCmdb.mesh_backend_config?(api_token, endpoint)

    super
  end

  def query(method, filter = {})
    if GeimserMeshCmdb.mesh_backend_config?
      return GeimserMeshCmdb.idoit_object_types if method == 'cmdb.object_types'
      return GeimserMeshCmdb.idoit_objects(filter) if method == 'cmdb.objects'
    end

    super
  end
end

Rails.application.config.to_prepare do
  require_dependency 'idoit'

  class << Idoit
    prepend GeimserMeshIdoitBridge unless ancestors.include?(GeimserMeshIdoitBridge)
  end
end

Rails.application.config.after_initialize do
  GeimserMeshCmdb.ensure_scheduler!
rescue StandardError => error
  Rails.logger.warn("Geimser Mesh network refresh scheduler setup skipped: #{error.class}: #{error.message}")
end
