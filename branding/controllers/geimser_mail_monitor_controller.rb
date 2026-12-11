require 'json'
require 'net/http'
require 'uri'

# Monitor de correo: el ITSM consulta la API del monitor de correos del hosting
# (monitor.geimser.cl/api.php) desde el servidor. El token nunca llega al navegador.
class GeimserMailMonitorController < ApplicationController
  before_action :authentication_check
  before_action :require_internal_user!
  before_action :set_no_store_headers

  ALLOWED_PARAMS = %w[desde hasta dir estado causa remitente q p].freeze

  def summary
    upstream = monitor_request(Net::HTTP::Get, 'resumen', filter_params)
    render_proxied_json(upstream)
  rescue StandardError => error
    render_unavailable(error)
  end

  def sync
    upstream = monitor_request(Net::HTTP::Post, 'sync', {}, read_timeout: 150)
    render_proxied_json(upstream)
  rescue StandardError => error
    render_unavailable(error)
  end

  def export
    upstream = monitor_request(Net::HTTP::Get, 'csv', filter_params, read_timeout: 90)
    return render_proxied_json(upstream) unless upstream.is_a?(Net::HTTPSuccess)

    send_data upstream.body,
              type:        'text/csv; charset=utf-8',
              disposition: upstream['Content-Disposition'].presence || 'attachment; filename="correos.csv"'
  rescue StandardError => error
    render_unavailable(error)
  end

  private

  def monitor_url
    ENV.fetch('GEIMSER_MAIL_MONITOR_URL', 'https://monitor.geimser.cl/api.php').to_s.strip
  end

  def monitor_token
    ENV['GEIMSER_MAIL_MONITOR_TOKEN'].to_s.strip
  end

  def filter_params
    ALLOWED_PARAMS.each_with_object({}) do |key, memo|
      value = params[key].to_s.strip
      memo[key] = value[0, 200] if value.present?
    end
  end

  def monitor_request(klass, action, query, read_timeout: 30)
    raise ArgumentError, 'missing_token' if monitor_token.blank?

    uri = URI.parse(monitor_url)
    uri.query = URI.encode_www_form(query.merge('accion' => action))
    request = klass.new(uri)
    request['Authorization'] = "Bearer #{monitor_token}"
    request['X-Monitor-Token'] = monitor_token
    request['Accept'] = 'application/json'

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 6, read_timeout: read_timeout) do |http|
      http.request(request)
    end
  end

  def render_proxied_json(upstream)
    if upstream.code.to_i == 401
      return render json: { error: 'El monitor de correos rechazó el token: GEIMSER_MAIL_MONITOR_TOKEN no coincide con api_token.' }, status: :bad_gateway
    end

    payload = JSON.parse(upstream.body.to_s)
    status = upstream.code.to_i.between?(200, 599) ? upstream.code.to_i : 502
    render json: payload, status: status
  rescue JSON::ParserError
    render json: { error: "El monitor de correos respondió HTTP #{upstream.code} sin datos válidos." }, status: :bad_gateway
  end

  def render_unavailable(error)
    message = if error.is_a?(ArgumentError) && error.message == 'missing_token'
                'Falta configurar GEIMSER_MAIL_MONITOR_TOKEN en el ITSM.'
              else
                Rails.logger.warn("[geimser-mail-monitor] #{error.class}: #{error.message}")
                'No fue posible conectar con el monitor de correos.'
              end
    render json: { error: message }, status: :service_unavailable
  end

  def require_internal_user!
    return if geimser_module_access_allowed?

    render json: { error: 'Forbidden' }, status: :forbidden
  end

  def set_no_store_headers
    response.headers['Cache-Control'] = 'no-store, no-cache, must-revalidate, max-age=0'
    response.headers['Pragma'] = 'no-cache'
  end
end
