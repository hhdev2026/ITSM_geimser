require 'base64'
require 'erb'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'securerandom'
require 'set'
require 'socket'
require 'timeout'
require 'uri'

class GeimserMeshLoginController < ApplicationController
  before_action :authentication_check, except: %i[bot_login bot_handoff demo demo_session search cmdb_assets]
  # The assistant consumes a short-lived, single-use handoff from its own
  # origin after the ITSM login completes. It needs the same narrow CORS
  # response policy as the session probe; the token itself remains signed,
  # expires quickly, and is invalidated on first read.
  before_action :allow_bot_session_origin!, only: %i[bot_session bot_handoff]
  before_action :require_internal_user!, except: %i[access bot_login bot_session bot_handoff demo demo_session search cmdb_assets]
  before_action :require_admin!, only: %i[show]
  # The signed, short-lived demo ticket is the authorization proof for this
  # endpoint. Zammad replaces Rails' default callback with verify_csrf_token.
  skip_before_action :verify_csrf_token, only: %i[demo_session], raise: false

  def show
    key = mesh_login_key
    return render plain: 'Remote access is not configured.', status: :service_unavailable if key.blank?

    record_remote_action('control', GeimserMeshCmdb::RemoteAsset.find_by(mesh_node_id: requested_mesh_node_id), 'Sesion remota abierta')
    redirect_to mesh_target_url(mesh_login_token(key)), allow_other_host: true
  end

  def access
    render json: {
      module_access: geimser_module_access_allowed?,
      admin: current_user&.permissions?('admin') == true,
    }
  end

  def assets
    records = GeimserMeshCmdb.sync
    render json: {
      synced_at: Time.now.utc.iso8601,
      count: records.length,
      assets: records.map { |record| serialize_remote_asset(record) },
    }
  end

  # Muestra lo guardado, sin contactar al equipo.
  def peripherals
    render_peripherals
  end

  # Pide los datos al equipo en segundo plano si faltan o estan antiguos.
  def refresh_peripherals
    render_peripherals do |asset|
      started = GeimserAssetPeripherals.request_refresh(asset, force: params[:force].to_s == 'true')
      record_remote_action('query', asset, 'Consulta de pantallas y perifericos') if started
    end
  end

  # Quien controlo, apago, encendio o consulto un equipo.
  def remote_actions
    render json: { actions: GeimserRemoteAction.recent(params[:id].to_s) }
  end

  def users
    assets = GeimserMeshCmdb.sync.map { |record| serialize_remote_asset(record) }
    platform_index = user_platform_index
    users = geimser_users(platform_index).map do |user|
      serialize_cmdb_user(user, platform_index[user.login.to_s.downcase], assets)
    end

    summary = {
      total: users.length,
      with_assets: users.count { |user| user[:assets_count].positive? },
      without_assets: users.count { |user| user[:assets_count].zero? },
      online: users.count { |user| user[:state] == 'online' },
      offline: users.count { |user| user[:state] == 'offline' },
      platforms: users.map { |user| user.dig(:platform, :servicio) }.compact_blank.uniq.length,
      orphan_assets: orphan_assets(users, assets).length,
    }

    render json: {
      synced_at: Time.now.utc.iso8601,
      summary: summary,
      users: users,
      orphan_assets: orphan_assets(users, assets),
    }
  end

  def inventory_map
    GeimserInventoryWorkspace.ensure_table
    # MeshCentral's NeDB database can grow large. The scheduler keeps the
    # local asset cache current, while this endpoint remains responsive for
    # every map poll.
    GeimserMeshCmdb.cached_records

    records = GeimserInventoryWorkspace.order(:code).to_a
    inventory_users_list = inventory_users
    users_by_id = inventory_users_list.index_by(&:id)
    users_by_id.merge!(User.where(id: records.filter_map(&:user_id)).index_by(&:id))
    users_by_identity = inventory_user_identity_index(inventory_users_list)
    assets_by_id = GeimserMeshCmdb::RemoteAsset.where(id: records.filter_map(&:asset_id)).index_by(&:id)

    # Loading the plan is polled by every open browser. Do not make its response
    # wait for one MeshCentral network query per workstation: the synchronized
    # local asset cache already contains the latest known hostname, user and IP.
    # This keeps assignment saves fast and prevents a slow remote agent from
    # making the map look as if the save itself had failed.

    response.headers['Cache-Control'] = 'no-store, no-cache, must-revalidate, max-age=0, private'
    response.headers['Pragma'] = 'no-cache'
    response.headers['Expires'] = '0'

    payload = records.map do |record|
      asset = assets_by_id[record.asset_id]
      observed_user, observed_user_name = observed_inventory_user_for_asset(asset, users_by_identity)

      serialize_inventory_workspace(
        record,
        users_by_id[record.user_id],
        asset,
        observed_user: observed_user,
        observed_user_name: observed_user_name,
      )
    end

    render json: payload
  end

  def inventory_csrf
    render json: { csrf_token: form_authenticity_token }
  end

  def inventory_options
    GeimserInventoryWorkspace.ensure_table

    response.headers['Cache-Control'] = 'no-store, no-cache, must-revalidate, max-age=0, private'
    response.headers['Pragma'] = 'no-cache'
    response.headers['Expires'] = '0'

    render json: {
      users: inventory_users.map { |user| serialize_inventory_user_option(user) },
      assets: GeimserMeshCmdb.cached_records.map { |record| serialize_inventory_asset_option(record) },
    }
  end

  def recommend_asset
    user = User.find_by(id: params[:user_id])
    return render json: {} if user.blank?

    assets = GeimserMeshCmdb.sync
    platform = user_platform_index[user.login.to_s.downcase] || user_platform_index[user.email.to_s.downcase]
    matched = assets_for_user(user, platform, assets.map { |record| serialize_remote_asset(record) }).first
    record = assets.find { |asset| asset.mesh_node_id == matched[:id] } if matched.present?

    render json: record.present? ? { asset_id: record.id } : {}
  end

  def recommend_user
    asset = GeimserMeshCmdb::RemoteAsset.find_by(id: params[:asset_id])
    return render json: {} if asset.blank?

    user = matched_inventory_user_for_asset(asset)
    if user.present?
      return render json: {
        user_id: user.id,
        name: inventory_user_name(user),
      }
    end

    pc_username = remote_asset_pc_username(asset)
    render json: pc_username.present? ? { pc_username: pc_username } : {}
  end

  def assign_inventory_map
    GeimserInventoryWorkspace.ensure_table

    code = params[:code].to_s.strip
    return render json: { error: 'code is required' }, status: :bad_request if code.blank?

    user_id = params[:user_id].presence&.to_i
    asset_id = params[:asset_id].presence&.to_i
    if user_id.present? && !User.exists?(id: user_id)
      return render json: { error: 'El usuario seleccionado ya no está disponible.' }, status: :unprocessable_entity
    end
    if asset_id.present? && !GeimserMeshCmdb::RemoteAsset.exists?(id: asset_id)
      return render json: { error: 'El equipo seleccionado ya no está disponible.' }, status: :unprocessable_entity
    end

    record = GeimserInventoryWorkspace.find_or_initialize_by(code: code)
    record.assign_attributes(
      user_id: user_id,
      asset_id: asset_id,
      temp_user_name: user_id.present? ? nil : params[:temp_user_name].to_s.strip.presence,
    )
    record.save!

    render json: serialize_inventory_workspace(
      record,
      user_id.present? ? User.find_by(id: user_id) : nil,
      asset_id.present? ? GeimserMeshCmdb::RemoteAsset.find_by(id: asset_id) : nil,
    )
  end

  def power_inventory_asset
    return render json: { error: 'No autorizado.' }, status: :forbidden if !geimser_module_access_allowed?

    asset = GeimserMeshCmdb::RemoteAsset.find_by(id: params[:asset_id])
    return render json: { error: 'Equipo no encontrado.' }, status: :not_found if asset.blank?

    # `action` is reserved by Rails for the controller method name. Keep the
    # requested power operation in its own parameter.
    action = params[:power_action].to_s
    result = perform_mesh_power_action(asset, action)
    record_remote_action(action, asset, result[:message] || result[:error]) if %w[wake shutdown].include?(action)
    status = result[:ok] ? :ok : result.fetch(:status, :service_unavailable)
    render json: result, status: status
  end

  def bot_session
    render json: bot_identity_payload
  end

  # Desktop login happens in the user's browser, so it needs a short-lived,
  # single-use handoff instead of relying on browser cookies.
  def bot_handoff
    token = params[:token].to_s
    unless token.match?(/\A[A-Za-z0-9_-]{64}\z/)
      return render json: { authenticated: false, error: 'Handoff inválido.' }, status: :bad_request
    end

    payload = consume_bot_handoff(token)
    return render json: { authenticated: false, error: 'Handoff expirado.' }, status: :gone if payload.blank?

    render json: payload
  end

  def bot_login
    origin = safe_bot_origin
    desktop_login = params[:desktop].to_s == '1'
    return render_bot_login_redirect(origin, desktop: desktop_login) if current_user.blank?

    payload = bot_identity_payload.merge(type: 'geimser:itsm-identity')
    handoff = issue_bot_handoff(payload)
    nonce = content_security_policy_nonce

    render html: [
      '<!doctype html>',
      '<html lang="es">',
      '<head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>Conectando con Mesa de Ayuda</title>',
      '<style>',
      'body{margin:0;min-height:100vh;display:grid;place-items:center;background:#07101d;color:#e5eefb;font-family:Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}',
      '.box{max-width:360px;padding:28px;text-align:center}',
      '.mark{display:inline-grid;width:44px;height:44px;place-items:center;border:1px solid rgba(85,244,255,.28);border-radius:12px;background:rgba(85,244,255,.08);color:#55f4ff;font-weight:800;margin-bottom:14px}',
      'h1{font-size:18px;margin:0 0 8px}p{font-size:13px;line-height:1.5;margin:0;color:#9fb1c8}',
      '</style>',
      '</head>',
      '<body>',
      '<main class="box">',
      '<span class="mark">G</span>',
      '<h1>Login ITSM confirmado</h1>',
      '<p>Volviendo al asistente de soporte.</p>',
      '</main>',
      "<script#{nonce.present? ? " nonce=\"#{ERB::Util.html_escape(nonce)}\"" : ''}>",
      '(function(){',
      "var origin=#{origin.to_json};",
      "var payload=#{payload.to_json};",
      "var handoff=#{handoff.to_json};",
      "var desktop=#{desktop_login.to_json};",
      'if(desktop){window.location.replace("forumitsm://auth?token="+encodeURIComponent(handoff));return;}',
      'if(window.opener&&!window.opener.closed){window.opener.postMessage(payload,origin);}',
      'setTimeout(function(){',
      '  if(window.opener&&!window.opener.closed){window.close();return;}',
      "  window.location.replace(origin + '/asistente?itsm_handoff=' + encodeURIComponent(handoff));",
      '},650);',
      '}());',
      '</script>',
      '</body>',
      '</html>',
    ].join.html_safe, layout: false
  end

  def demo
    nonce = content_security_policy_nonce
    render html: [
      '<!doctype html>',
      '<html lang="es">',
      '<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">',
      '<title>Geimser ITSM · Demo</title>',
      '<style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#07101d;color:#e7f4ff;font-family:Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}.box{text-align:center}.spinner{width:26px;height:26px;margin:0 auto 14px;border:2px solid rgba(255,255,255,.12);border-top-color:#27d8f4;border-radius:50%;animation:s .9s linear infinite}strong,span{display:block}strong{font-size:15px}span{margin-top:7px;color:rgba(255,255,255,.42);font-size:12px}@keyframes s{to{transform:rotate(360deg)}}</style>',
      '</head><body><main class="box"><i class="spinner"></i><strong>Abriendo ITSM real</strong><span id="status">Validando acceso comercial…</span></main>',
      "<script#{nonce.present? ? " nonce=\"#{ERB::Util.html_escape(nonce)}\"" : ''}>",
      '(async function(){',
      'var ticket=new URLSearchParams(window.location.hash.slice(1)).get("ticket");',
      'var status=document.getElementById("status");',
      'if(!ticket){status.textContent="El acceso demo no es válido.";return;}',
      'try{var response=await fetch("/geimser/demo/session",{method:"POST",credentials:"include",headers:{"Content-Type":"application/json"},body:JSON.stringify({ticket:ticket})});var payload=await response.json();if(!response.ok||!payload.redirect){throw new Error(payload.error||"No fue posible abrir ITSM.")}window.location.replace(payload.redirect);}catch(error){status.textContent=error.message||"No fue posible abrir ITSM.";}',
      '}());',
      '</script></body></html>',
    ].join.html_safe, layout: false
  end

  def demo_session
    payload = JSON.parse(request.raw_post.presence || '{}')
    return render json: { error: 'Acceso demo expirado.' }, status: :unauthorized unless valid_demo_ticket?(payload['ticket'])

    user = User.find_by(login: ENV.fetch('GEIMSER_DEMO_USER', 'demo@geimser.local'))
    return render json: { error: 'La cuenta demo no está configurada.' }, status: :service_unavailable if user.blank?

    current_user_set(user, 'geimser_demo')
    session[:persistent] = true
    session[:authentication_type] = 'geimser_demo'
    request.env['rack.session.options'][:expire_after] = 1.hour
    render json: { redirect: '/#dashboard' }
  rescue JSON::ParserError
    render json: { error: 'Solicitud inválida.' }, status: :bad_request
  end

  def search
    return render json: [], status: :unauthorized if !valid_cmdb_token?

    query = params[:query].to_s.downcase.strip
    records = GeimserMeshCmdb.sync
    records = GeimserMeshCmdb.filter_records(records, 'query' => query) if query.present?

    render json: records.first(20).map { |record| cmdb_search_result(record) }
  end

  def cmdb_assets
    return render json: { assets: [] }, status: :unauthorized if !valid_cmdb_token?

    records = GeimserMeshCmdb.sync
    render json: {
      synced_at: Time.now.utc.iso8601,
      count: records.length,
      assets: records.map { |record| serialize_inventory_asset_option(record) },
    }
  end

  private

  def record_remote_action(action, asset, result)
    GeimserRemoteAction.record(user: current_user, action: action, asset: asset, result: result, ip: request.remote_ip)
  end

  def requested_mesh_node_id
    URI.decode_www_form(safe_next_uri.query.to_s).to_h['node']
  end

  def valid_demo_ticket?(ticket)
    return false if ticket.blank?

    uri = URI.parse(ENV.fetch('GEIMSER_DEMO_VERIFY_URL', 'https://www.geimser.cl/api/experience/demo-ticket'))
    request = Net::HTTP::Post.new(uri)
    request['Content-Type'] = 'application/json'
    request.body = { product: 'itsm', ticket: ticket.to_s }.to_json
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 4, read_timeout: 6) do |http|
      http.request(request)
    end
    response.is_a?(Net::HTTPSuccess) && JSON.parse(response.body)['valid'] == true
  rescue StandardError
    false
  end

  def mesh_login_key
    key = ENV['MESH_LOGIN_KEY'].to_s.strip
    return if key !~ /\A[0-9a-f]{160}\z/i

    [key].pack('H*')
  end

  def mesh_login_token(key)
    payload = {
      u:    "user//#{ENV.fetch('MESH_LOGIN_USER', 'admin')}",
      a:    3,
      time: Time.now.to_i,
    }

    cipher = OpenSSL::Cipher.new('aes-256-gcm')
    cipher.encrypt
    iv = SecureRandom.random_bytes(12)
    cipher.key = key.byteslice(0, 32)
    cipher.iv = iv

    encrypted = cipher.update(payload.to_json) + cipher.final
    Base64.strict_encode64(iv + cipher.auth_tag + encrypted).tr('+/', '@$')
  end

  def mesh_target_url(login)
    uri = URI.parse(mesh_public_url)
    destination = safe_next_uri
    uri.path = destination.path
    uri.query = URI.encode_www_form(URI.decode_www_form(destination.query.to_s) + [['login', login]])
    uri.to_s
  end

  def mesh_public_url
    explicit_public_url = ENV['MESH_PUBLIC_URL'].to_s.strip
    public_url = explicit_public_url
    public_url = "https://#{ENV['MESH_HOSTNAME']}" if public_url.blank? && ENV['MESH_HOSTNAME'].present?
    public_url = 'https://remoto.geimser.cl' if public_url.blank?
    public_url = "https://#{public_url}" if public_url !~ %r{\Ahttps?://}i

    uri = URI.parse(public_url)
    if uri.host.blank?
      uri.host = 'remoto.geimser.cl'
    elsif explicit_public_url.blank?
      itsm_hosts = [
        "#{request.host}:#{request.port}",
        request.host,
        ENV['ZAMMAD_FQDN'].to_s,
        ENV['ZAMMAD_FQDN'].to_s.split(':').first,
        'itsm.geimser.cl',
      ].compact_blank

      if itsm_hosts.include?(uri.host) || itsm_hosts.include?("#{uri.host}:#{uri.port}")
        uri.host = 'remoto.geimser.cl'
        uri.port = nil
      end
    end

    uri.scheme = uri.scheme.presence || 'https'
    uri.path = ''
    uri.query = nil
    uri.fragment = nil
    uri.to_s.sub(%r{/\z}, '')
  rescue URI::InvalidURIError
    'https://remoto.geimser.cl'
  end

  def safe_next_uri
    requested = params[:next].to_s
    return URI.parse('/') if requested.blank?

    uri = URI.parse(requested)
    return URI.parse('/') if uri.host.present? || uri.scheme.present?

    path = uri.path.presence || '/'
    return URI.parse('/meshagents') if path == '/meshagents'
    return URI.parse('/') if path != '/'

    query = URI.decode_www_form(uri.query.to_s).to_h.slice('node', 'gotonode', 'viewmode', 'hide', 'geimserautoconnect')
    node_value = query['node'].presence || query['gotonode'].presence
    return URI.parse('/') if node_value.blank? || node_value !~ %r{\A(?:node//)?[A-Za-z0-9@$_=-]+\z}
    node_value = "node//#{node_value}" unless node_value.start_with?('node//')

    URI.parse("/?#{URI.encode_www_form(
      'node' => node_value,
      'gotonode' => node_value.split('/', 3).last,
      'viewmode' => '11',
      'hide' => '0',
      'geimserautoconnect' => '1',
    )}")
  rescue URI::InvalidURIError, ArgumentError
    URI.parse('/')
  end

  def valid_cmdb_token?
    expected = ENV['GEIMSER_CMDB_TOKEN'].to_s
    return false if expected.blank?

    token = params[:token].to_s.presence || request.authorization.to_s.sub(/\ABearer\s+/i, '')
    ActiveSupport::SecurityUtils.secure_compare(token, expected)
  rescue StandardError
    false
  end

  def perform_mesh_power_action(asset, action)
    case action
    when 'wake'
      run_meshctrl_power(asset, '--wake').presence || wake_asset_by_lan(asset)
    when 'shutdown'
      run_meshctrl_power(asset, '--off').presence || {
        ok: false,
        error: 'La accion de apagado requiere configurar MeshCtrl en el servidor.',
        status: :service_unavailable,
      }
    else
      { ok: false, error: 'Accion no valida.', status: :bad_request }
    end
  end

  def run_meshctrl_power(asset, flag)
    meshctrl_path = [
      ENV['GEIMSER_MESHCTRL_PATH'].to_s.strip.presence,
      '/opt/geimser-meshctrl/meshctrl.js',
    ].find { |path| path.present? && File.file?(path) }
    return if meshctrl_path.blank?

    node_id = GeimserMeshCmdb.meshctrl_node_id(asset.mesh_node_id)
    return if node_id.blank?

    command = [
      ENV.fetch('GEIMSER_MESHCTRL_NODE', 'node'),
      meshctrl_path,
      '--url',
      meshctrl_url,
      '--loginuser',
      ENV.fetch('MESH_LOGIN_USER', 'admin'),
    ]

    if ENV['MESH_LOGIN_PASS'].present?
      command += ['--loginpass', ENV['MESH_LOGIN_PASS']]
    elsif ENV['MESH_LOGIN_KEY'].present?
      command += ['--loginkey', ENV['MESH_LOGIN_KEY']]
    else
      return {
        ok: false,
        error: 'Falta MESH_LOGIN_PASS o MESH_LOGIN_KEY para ejecutar MeshCtrl.',
        status: :service_unavailable,
      }
    end

    # MeshCentral responde "ok" a poweraction aunque el agente no este
    # conectado y descarta la orden en silencio. Antes de apagar se confirma la
    # conexion real del agente para no informar un apagado que no ocurrira.
    if flag == '--off'
      agent_state = mesh_agent_connection_state(command, node_id)
      if agent_state == :disconnected
        asset.update_columns(status: 'offline') if asset.respond_to?(:update_columns) && asset.status == 'online'
        return {
          ok: false,
          error: 'El agente MeshCentral de este equipo no esta conectado. MeshCentral no puede apagarlo; si el equipo sigue encendido, revise el agente o su red.',
          status: :conflict,
        }
      elsif agent_state == :missing
        return {
          ok: false,
          error: 'El equipo ya no existe en MeshCentral. Actualice el inventario.',
          status: :not_found,
        }
      end
    end

    command += ['devicepower', flag, '--id', node_id]

    stdout = ''
    stderr = ''
    process_status = nil
    Timeout.timeout(20) do
      stdout, stderr, process_status = Open3.capture3(*command)
    end

    ok = process_status.success? && [stdout, stderr].join("\n").downcase.include?('ok')
    success_message = if flag == '--off'
                        'Orden de apagado entregada al agente. El equipo se apagara en unos segundos.'
                      else
                        'Solicitud enviada a MeshCentral.'
                      end
    {
      ok: ok,
      action: flag == '--wake' ? 'wake' : 'shutdown',
      message: ok ? success_message : 'MeshCtrl no confirmo la accion.',
      output: [stdout, stderr].join("\n").strip.truncate(500),
      status: ok ? :ok : :bad_gateway,
    }
  rescue Timeout::Error
    { ok: false, error: 'MeshCtrl no respondio a tiempo.', status: :gateway_timeout }
  rescue StandardError => e
    { ok: false, error: "No se pudo ejecutar MeshCtrl: #{e.message}", status: :bad_gateway }
  end

  # Devuelve :connected, :disconnected, :missing o nil (no se pudo verificar).
  # Usa el listado en texto: el JSON de meshctrl se corta en 64 KB por pipe.
  def mesh_agent_connection_state(base_command, node_id)
    short_id = node_id.to_s.split('/', 3).last.to_s
    return if short_id.blank?

    stdout, _stderr, process_status = Timeout.timeout(15) do
      Open3.capture3(*(base_command + ['listdevices']))
    end
    return if !process_status.success? || stdout.blank?

    rows = stdout.each_line.filter_map do |line|
      line.match(/\A"([^"]+)",\s*".*",\s*\d+,\s*(\d+),\s*\d+\s*\z/)
    end
    return if rows.empty?

    row = rows.find { |match| match[1].split('/').last == short_id }
    return :missing if row.nil?

    row[2].to_i.positive? ? :connected : :disconnected
  rescue Timeout::Error, StandardError
    nil
  end

  def meshctrl_url
    explicit = ENV['GEIMSER_MESHCTRL_URL'].to_s.strip
    return explicit if explicit.present?

    public_url = mesh_public_url
    uri = URI.parse(public_url)
    uri.scheme = uri.scheme == 'https' ? 'wss' : 'ws'
    uri.path = ''
    uri.query = nil
    uri.fragment = nil
    uri.to_s
  rescue URI::InvalidURIError
    'wss://remoto.geimser.cl'
  end

  def wake_asset_by_lan(asset)
    macs = remote_asset_mac_addresses(asset)
    return {
      ok: false,
      error: 'No hay MAC disponible para despertar el equipo.',
      status: :service_unavailable,
    } if macs.blank?

    socket = UDPSocket.new
    socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_BROADCAST, true)
    macs.each do |mac|
      packet = ['ff' * 6 + mac.delete(':-').downcase * 16].pack('H*')
      socket.send(packet, 0, '255.255.255.255', 9)
      socket.send(packet, 0, '255.255.255.255', 7)
    end
    {
      ok: true,
      action: 'wake',
      message: "Paquete Wake-on-LAN enviado a #{macs.length} interfaz(es).",
    }
  rescue StandardError => e
    { ok: false, error: "No se pudo enviar Wake-on-LAN: #{e.message}", status: :bad_gateway }
  ensure
    socket&.close
  end

  def remote_asset_mac_addresses(asset)
    raw = JSON.parse(asset.raw.presence || '{}')
    network = raw.dig('sysinfo', 'network').to_h
    Array(network['netif']).filter_map do |iface|
      mac = iface['mac'].to_s.strip
      next if mac.blank?
      next if mac !~ /\A(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}\z/i

      mac
    end.uniq
  rescue StandardError
    []
  end

  def bot_identity_payload
    user = current_user
    {
      authenticated: true,
      tenant: 'geimser',
      user: serialize_bot_user(user),
      assertion: issue_bot_assertion(user),
    }
  end

  def bot_session_secret
    secret = ENV['ITSM_BOT_GEIMSER_SESSION_SECRET'].to_s
    raise 'ITSM_BOT_GEIMSER_SESSION_SECRET must contain at least 32 characters.' if secret.length < 32

    secret
  end

  def bot_assertion_roles(user)
    roles = []
    roles << 'admin' if user.permissions?('admin')
    roles << 'agent' if user.permissions?('ticket.agent')
    roles << 'customer' if roles.empty?
    roles
  end

  def issue_bot_assertion(user)
    now = Time.now.to_i
    email = (user.email.presence || user.login).to_s.strip.downcase
    raise 'The authenticated ITSM user has no valid email.' if email !~ /\A[^\s@]+@[^\s@]+\z/

    payload = {
      v: 1,
      tenant: 'geimser',
      sub: user.id.to_s,
      email: email,
      name: [user.firstname, user.lastname].compact_blank.join(' ').presence || email,
      roles: bot_assertion_roles(user),
      iat: now,
      exp: now + 120,
      jti: SecureRandom.hex(20),
    }
    encoded = Base64.urlsafe_encode64(payload.to_json, padding: false)
    signature = OpenSSL::HMAC.digest('SHA256', bot_session_secret, encoded)
    "#{encoded}.#{Base64.urlsafe_encode64(signature, padding: false)}"
  end

  def render_bot_login_redirect(origin, desktop: false)
    nonce = content_security_policy_nonce
    render html: [
      '<!doctype html>',
      '<html lang="es">',
      '<head>',
      '<meta charset="utf-8">',
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
      '<title>Login ITSM requerido</title>',
      '<style>',
      'body{margin:0;min-height:100vh;display:grid;place-items:center;background:#07101d;color:#e5eefb;font-family:Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}',
      '.box{max-width:380px;padding:28px;text-align:center}',
      '.mark{display:inline-grid;width:44px;height:44px;place-items:center;border:1px solid rgba(85,244,255,.28);border-radius:12px;background:rgba(85,244,255,.08);color:#55f4ff;font-weight:800;margin-bottom:14px}',
      'h1{font-size:18px;margin:0 0 8px}p{font-size:13px;line-height:1.5;margin:0 0 18px;color:#9fb1c8}a{display:inline-flex;border-radius:8px;background:#55f4ff;color:#07101d;font-weight:700;padding:10px 14px;text-decoration:none}',
      '</style>',
      '</head>',
      '<body>',
      '<main class="box">',
      '<span class="mark">G</span>',
      '<h1>Inicia sesión en ITSM</h1>',
      '<p>Después del login volveré automáticamente al asistente.</p>',
      '<a href="/#login">Iniciar sesión</a>',
      '</main>',
      "<script#{nonce.present? ? " nonce=\"#{ERB::Util.html_escape(nonce)}\"" : ''}>",
      '(function(){',
      "window.localStorage.setItem('geimserBotReturnOrigin', #{origin.to_json});",
      "window.localStorage.setItem('geimserBotReturnMode', #{desktop ? '"desktop"' : '"web"'});",
      "window.location.replace('/#login');",
      '}());',
      '</script>',
      '</body>',
      '</html>',
    ].join.html_safe, layout: false
  end

  def issue_bot_handoff(payload)
    token = SecureRandom.urlsafe_base64(48)
    Rails.cache.write("geimser:bot-handoff:#{token}", payload, expires_in: 90.seconds)
    token
  end

  def consume_bot_handoff(token)
    cache_key = "geimser:bot-handoff:#{token}"
    claim_key = "#{cache_key}:claimed"
    claimed = Rails.cache.write(claim_key, true, expires_in: 90.seconds, unless_exist: true)
    return unless claimed

    payload = Rails.cache.read(cache_key)
    Rails.cache.delete(cache_key)
    payload
  end

  def serialize_bot_user(user)
    {
      id: user.id,
      login: user.login,
      email: user.email.presence || user.login,
      firstname: user.firstname,
      lastname: user.lastname,
      name: [user.firstname, user.lastname].compact_blank.join(' ').presence || user.email.presence || user.login,
      area: user.organization&.name,
      organization: user.organization&.name,
    }
  end

  def safe_bot_origin
    requested = params[:return_origin].to_s.presence
    allowed = bot_allowed_origins
    return allowed.first if requested.blank?

    uri = URI.parse(requested)
    origin = "#{uri.scheme}://#{uri.host}#{uri.port && ![80, 443].include?(uri.port) ? ":#{uri.port}" : ''}"
    return origin if allowed.include?(origin)

    allowed.first
  rescue URI::InvalidURIError
    allowed.first
  end

  def bot_allowed_origins
    ENV.fetch('GEIMSER_BOT_ORIGINS', 'https://iabot.geimser.cl,https://botitsm.vercel.app,https://botitsm-atlas-devs-projects.vercel.app,https://botitsm-git-main-atlas-devs-projects.vercel.app,http://localhost:3000')
      .split(',')
      .map(&:strip)
      .reject(&:blank?)
  end

  def require_internal_user!
    return if geimser_module_access_allowed?

    render plain: 'Forbidden', status: :forbidden
  end

  def allow_bot_session_origin!
    origin = request.headers['Origin'].to_s
    return if origin.blank?

    unless bot_allowed_origins.include?(origin)
      render json: { error: 'Origin not allowed.' }, status: :forbidden
      return
    end

    response.set_header('Access-Control-Allow-Origin', origin)
    response.set_header('Access-Control-Allow-Credentials', 'true')
    response.set_header('Vary', 'Origin')
  end

  def require_admin!
    return if current_user_has_permission?('admin')

    render plain: 'Forbidden', status: :forbidden
  end

  def current_user_has_permission?(permission)
    user = current_user
    return false if user.blank?

    user.permissions?(permission)
  end

  def cmdb_search_result(record)
    title = record.name.presence || record.hostname.presence || record.mesh_node_id
    label = [
      title,
      record.group_name.presence,
      record.os_name.presence,
      record.status.presence,
    ].compact.join(' | ')

    {
      value: record.mesh_node_id,
      label: label,
      id: record.id,
      session_url: record.session_url,
    }
  end

  def inventory_users
    base_scope = User.where(active: true)
      .where.not(id: 1)
      .where.not(login: [nil, '', '-'])
      .where.not("LOWER(login) LIKE '%zammad.org'")

    geimser_scope = base_scope.where("LOWER(login) LIKE '%@geimser.local' OR LOWER(email) LIKE '%@geimser.local'")
    records = geimser_scope.order(:firstname, :lastname, :login).limit(2_000).to_a
    return records if records.present?

    base_scope.order(:firstname, :lastname, :login).limit(2_000).to_a
  end

  def serialize_inventory_workspace(record, user, asset, observed_user: nil, observed_user_name: nil)
    details = asset.present? ? remote_asset_details(asset) : {}
    visible_user = observed_user || user
    visible_user_name = observed_user_name.presence || (visible_user.present? ? inventory_user_name(visible_user) : record.temp_user_name)
    {
      id: record.id,
      code: record.code,
      updated_at: record.updated_at&.iso8601,
      room: inventory_room_for(record.code),
      seat_label: record.code.to_s.split('-', 2).last,
      user_id: visible_user&.id,
      assigned_user_id: user&.id,
      asset_id: asset&.id,
      user_name: visible_user_name,
      user_email: visible_user&.email,
      user_role: visible_user&.roles&.map(&:name)&.join(', '),
      user_area: visible_user&.organization&.name,
      user_source: observed_user_name.present? ? 'mesh' : (user.present? || record.temp_user_name.present? ? 'manual' : nil),
      asset_hostname: asset&.name.presence || asset&.hostname,
      asset_ip: remote_asset_ip_address(asset),
      asset_status: inventory_asset_status(asset),
      asset_brand: details[:manufacturer],
      asset_model: details[:model],
      asset_remote_url: asset&.session_url,
      asset_node_id: asset&.mesh_node_id,
    }
  end

  def serialize_inventory_user_option(user)
    {
      id: user.id,
      name: inventory_user_name(user),
      email: user.email,
      area: user.organization&.name,
    }
  end

  def serialize_inventory_asset_option(record)
    details = remote_asset_details(record)
    title = record.name.presence || record.hostname.presence || record.mesh_node_id
    connected_agent = remote_asset_pc_username(record)
    {
      id: record.id,
      node_id: record.mesh_node_id,
      name: title,
      hostname: record.hostname,
      group: record.group_name,
      os: record.os_name,
      ip: remote_asset_ip_address(record),
      status: inventory_asset_status(record),
      raw_status: record.status,
      occupant: connected_agent,
      connected_agent: connected_agent,
      session_url: record.session_url,
      brand: details[:manufacturer],
      model: details[:model],
      last_seen_at: record.last_seen_at&.iso8601,
      updated_at: record.updated_at&.iso8601,
    }
  end

  def inventory_user_name(user)
    [user.firstname, user.lastname].compact_blank.join(' ').presence || user.email.presence || user.login
  end

  def inventory_user_identity_index(users)
    users.each_with_object({}) do |user, index|
      given_names = user.firstname.to_s.split(/\s+/).reject(&:blank?)
      family_names = user.lastname.to_s.split(/\s+/).reject(&:blank?)
      aliases = [
        user.login,
        user.email,
        user.login.to_s.split('@').first,
        user.email.to_s.split('@').first,
        [user.firstname, user.lastname].compact_blank.join(' '),
      ]

      # Windows accounts commonly use the first given name plus one surname
      # (for example, ximena.cofre), while Zammad stores full legal names.
      aliases.concat(given_names.product(family_names).map { |given, family| "#{given}#{family}" })

      aliases.filter_map { |value| inventory_identity_key(value) }.each do |key|
        index[key] ||= user
      end
    end
  end

  def observed_inventory_user_for_asset(asset, users_by_identity)
    return [nil, nil] if asset.blank? || asset.status != 'online'

    observed_name = remote_asset_pc_username(asset)
    return [nil, nil] if observed_name.blank?

    [users_by_identity[inventory_identity_key(observed_name)], observed_name]
  end

  def inventory_identity_key(value)
    identity = value.to_s.strip.tr('\\', '/').split('/').last.to_s.split('@').first.to_s
    identity = I18n.transliterate(identity).downcase.gsub(/[^a-z0-9]/, '')
    identity.length >= 3 ? identity : nil
  end

  def inventory_room_for(code)
    prefix = code.to_s.split('-', 2).first
    return 'Sala KREA (1er Piso)' if prefix == 'KREA'
    return 'Sala Huerfanos 2do Piso' if prefix == 'HUERFANOS'
    return 'SALA MERCED 2do Piso' if prefix == 'MERCED'

    prefix
  end

  def inventory_asset_status(asset)
    return if asset.blank?

    asset.status == 'online' ? 'Activo' : 'Fuera de Linea'
  end

  def matched_inventory_user_for_asset(asset)
    serialized_asset = serialize_remote_asset(asset)
    platform_index = user_platform_index

    inventory_users.find do |user|
      platform = platform_index[user.login.to_s.downcase] || platform_index[user.email.to_s.downcase]
      assets_for_user(user, platform, [serialized_asset]).present?
    end
  end

  def remote_asset_pc_username(record)
    raw = JSON.parse(record.raw.presence || '{}')
    candidates = [
      raw['user'],
      raw['username'],
      raw['users'],
      raw['upnusers'],
      raw['lusers'],
      raw.dig('sysinfo', 'users'),
      raw.dig('sysinfo', 'upnusers'),
    ].flatten.compact_blank.map(&:to_s)

    candidates
      .map { |value| value.split(/[\\\/]/).last.split('@').first.strip }
      .find { |value| value.length >= 3 }
  rescue StandardError
    nil
  end

  def remote_asset_ip_address(record)
    return if record.blank?

    raw = JSON.parse(record.raw.presence || '{}')
    # The agent's adapter data represents the IPv4 displayed by ipconfig.
    # MeshCentral's connection address is only used when the agent has not
    # reported its network interface information yet.
    agent_ipv4 = remote_network_interface_ipv4_addresses(raw)
      .find { |ip| usable_inventory_ip?(ip) }
    return agent_ipv4 if agent_ipv4.present?

    candidates = [
      record.ip_address,
      raw['ip'],
      raw['addr'],
      raw['lastaddr'],
      raw['iploc'],
    ]

    candidates.flat_map { |value| extract_ipv4_addresses(value) }
      .find { |ip| usable_inventory_ip?(ip) && !mesh_internal_ipv4?(ip) }
  rescue StandardError
    fallback_ip = record&.ip_address
    fallback_ip if usable_inventory_ip?(fallback_ip) && !mesh_internal_ipv4?(fallback_ip)
  end

  def remote_network_interface_ipv4_addresses(raw)
    sysinfo = raw.to_h['sysinfo'].to_h
    network_sources = [sysinfo['network'], sysinfo, raw.to_h['network'], raw].compact
    interfaces = network_sources.flat_map { |source| remote_network_interfaces(source) }
    interfaces
      .sort_by { |iface| virtual_network_interface?(iface) ? 1 : 0 }
      .flat_map do |iface|
        data = iface.to_h
        [data['ipv4'], data['IPv4'], data['ip'], data['addr'], data['address'], data['addresses'], data['ipAddress']]
          .flat_map { |value| extract_ipv4_addresses(value) }
      end
  end

  def remote_network_interfaces(source)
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

  def mesh_internal_ipv4?(ip)
    ip.start_with?('172.18.')
  end

  def render_peripherals
    asset = GeimserMeshCmdb::RemoteAsset.find_by(mesh_node_id: params[:id].to_s)
    return render json: { error: 'Equipo no encontrado.' }, status: :not_found if asset.blank?

    yield asset if block_given?
    render json: GeimserAssetPeripherals.state(asset)
  end

  # MeshCentral guarda la ficha de Windows en sysinfo.hardware.
  def remote_asset_hardware(sysinfo)
    hardware = sysinfo['hardware'].to_h
    windows = hardware['windows'].to_h
    ids = hardware['identifiers'].to_h
    memory = Array.wrap(windows['memory']).grep(Hash)
    memory_bytes = memory.sum { |slot| slot['Capacity'].to_i }
    screens = Array.wrap(windows['gpu']).grep(Hash)

    {
      manufacturer: hardware_text(ids['chassis_manufacturer']) || hardware_text(ids['board_vendor']),
      model: hardware_text(ids['product_name']) || hardware_text(ids['board_name']),
      serial: hardware_text(ids['bios_serial']) || hardware_text(ids['chassis_serial']) || hardware_text(ids['board_serial']),
      cpu: hardware_text(ids['cpu_name']),
      memory: memory_bytes.positive? ? "#{hardware_gigabytes(memory_bytes, 1024**3)} (#{memory.length} #{memory.length == 1 ? 'módulo' : 'módulos'})" : nil,
      storage: Array.wrap(windows['drives']).grep(Hash).filter_map do |drive|
        name = hardware_text(drive['Model']) || hardware_text(drive['Caption'])
        [name, drive['Size'].to_i.positive? ? hardware_gigabytes(drive['Size'].to_i, 1000**3) : nil].compact.join(' · ') if name
      end,
      gpu: screens.filter_map { |screen| hardware_text(screen['Name']) }.uniq,
      resolution: screens.filter_map do |screen|
        width = screen['CurrentHorizontalResolution'].to_i
        height = screen['CurrentVerticalResolution'].to_i
        "#{width} × #{height}" if width.positive? && height.positive?
      end.uniq,
    }
  end

  def hardware_gigabytes(bytes, unit)
    "#{(bytes / unit.to_f).round} GB"
  end

  # Los fabricantes de placas dejan textos de relleno en estos campos.
  def hardware_text(value)
    text = value.to_s.delete("\u0000").squish
    return if text.blank? || text.match?(/\A(to be filled|default string|system (manufacturer|product name|serial number)|not (specified|applicable)|none|0+\z)/i)

    text
  end

  def serialize_remote_asset(record)
    {
      id: record.mesh_node_id,
      mesh_group_id: record.mesh_group_id,
      group: record.group_name,
      name: record.name,
      hostname: record.hostname,
      os: record.os_name,
      ip: remote_asset_ip_address(record),
      status: record.status,
      last_seen_at: record.last_seen_at&.iso8601,
      session_url: record.session_url,
      updated_at: record.updated_at&.iso8601,
      details: remote_asset_details(record),
    }
  end

  def geimser_users(platform_index)
    logins = platform_index.keys
    scope = User.where(active: true)
    scope = scope.where('LOWER(login) IN (?) OR LOWER(email) IN (?)', logins, logins) if logins.present?

    records = scope.order(:firstname, :lastname, :login).limit(2_000).to_a
    return records if records.present? && logins.present?

    User.where(active: true).where("LOWER(email) LIKE '%@geimser.local' OR LOWER(login) LIKE '%@geimser.local'")
      .order(:firstname, :lastname, :login)
      .limit(2_000)
      .to_a
  end

  def serialize_cmdb_user(user, platform, assets)
    matched_assets = assets_for_user(user, platform, assets)
    state = if matched_assets.any? { |asset| asset[:status] == 'online' }
              'online'
            elsif matched_assets.present?
              'offline'
            else
              'unassigned'
            end

    {
      id: user.id,
      name: [user.firstname, user.lastname].compact_blank.join(' ').presence || user.login,
      firstname: user.firstname,
      lastname: user.lastname,
      login: user.login,
      email: user.email,
      organization: user.organization&.name,
      state: state,
      assets_count: matched_assets.length,
      platform: platform.to_h.slice(:area, :cargo, :cliente, :servicio, :campana, :rut, :reg),
      assets: matched_assets,
    }
  end

  def assets_for_user(user, platform, assets)
    tokens = user_match_tokens(user, platform)
    return [] if tokens.blank?

    strong = assets.select do |asset|
      asset_text = [
        asset[:name],
        asset[:hostname],
        asset[:group],
        asset.dig(:details, :computer_name),
      ].compact.join(' ').downcase

      tokens.any? { |token| token.length >= 4 && asset_text.include?(token) }
    end

    strong.first(5)
  end

  def user_match_tokens(user, platform)
    local = user.login.to_s.split('@').first
    names = [user.firstname, user.lastname, platform.to_h[:nombre_completo]].compact.join(' ')
    [
      local,
      *local.split(/[._-]+/),
      *names.downcase.split(/\W+/),
    ].map { |token| token.to_s.downcase.strip }.select { |token| token.length >= 4 }.uniq
  end

  def orphan_assets(users, assets)
    used_ids = users.flat_map { |user| user[:assets].map { |asset| asset[:id] } }.compact.to_set
    assets.reject { |asset| used_ids.include?(asset[:id]) }
  end

  def user_platform_index
    path = ENV.fetch('GEIMSER_USER_PLATFORM_FILE', '/opt/zammad/storage/geimser_users_platform.json')
    return {} if path.blank? || !File.exist?(path)

    rows = JSON.parse(File.read(path))
    Array(rows).each_with_object({}) do |row, memo|
      data = row.to_h.symbolize_keys.except(:password)
      key = data[:login].presence || data[:email].presence
      memo[key.to_s.downcase] = data if key.present?
    end
  rescue StandardError => error
    Rails.logger.warn("Geimser user platform file ignored: #{error.class}: #{error.message}")
    {}
  end

  def remote_asset_details(record)
    raw = JSON.parse(record.raw.presence || '{}')
    sysinfo = raw['sysinfo'].to_h
    system = sysinfo['system'].to_h
    osinfo = sysinfo['osinfo'].to_h
    osinfo = sysinfo.dig('hardware', 'windows', 'osinfo').to_h if osinfo.empty?
    hardware = remote_asset_hardware(sysinfo)
    agent = raw['agent'].to_h
    network = sysinfo['network'].to_h
    netifs = Array(network['netif']).filter_map do |iface|
      [
        iface['name'].presence || iface['desc'].presence,
        Array(iface['ip']).compact_blank.join(', ').presence,
        iface['mac'].presence,
      ].compact.join(' · ').presence
    end

    {
      mesh_node_id: record.mesh_node_id,
      mesh_group_id: record.mesh_group_id,
      computer_name: system['Name'].presence || raw['host'].presence || record.hostname,
      manufacturer: system['Manufacturer'].presence || hardware[:manufacturer],
      model: system['Model'].presence || hardware[:model],
      serial: system['SerialNumber'].presence || system['Serial'].presence || hardware[:serial],
      **hardware.slice(:cpu, :memory, :storage, :gpu, :resolution),
      os_caption: osinfo['Caption'].presence || record.os_name,
      os_version: osinfo['Version'].presence,
      os_build: osinfo['BuildNumber'].presence,
      agent_id: agent['id'].presence,
      agent_version: agent['ver'].presence,
      mesh_capabilities: agent['caps'].presence,
      last_address: raw['lastaddr'].presence,
      first_seen_at: GeimserMeshCmdb.time(raw['firstconnect'])&.iso8601,
      last_connect_at: GeimserMeshCmdb.time(raw['lastconnect'])&.iso8601,
      last_ping_at: GeimserMeshCmdb.time(raw['lastping'])&.iso8601,
      network_interfaces: netifs,
    }.compact_blank
  rescue StandardError
    {
      mesh_node_id: record.mesh_node_id,
      mesh_group_id: record.mesh_group_id,
    }.compact_blank
  end
end
