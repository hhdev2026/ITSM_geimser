# frozen_string_literal: true

require 'openssl'
require 'open3'
require 'socket'
require 'timeout'

# Vigila el propio ITSM desde el programador de Zammad y crea un ticket cuando
# algo necesita atencion. No vuelve a crear uno mientras el anterior siga abierto.
# Si el ITSM entero se cae, avisa .github/workflows/disponibilidad.yaml.
class GeimserHealthWatch
  BACKUP_DIR = '/var/tmp/zammad'
  BACKUP_MAX_AGE = 26.hours
  RESTORE_MAX_AGE = 9.days
  DISK_LIMIT = 85
  CERT_MIN_DAYS = 14

  class << self
    def run
      problems.each { |title, detail| open_ticket("[Alerta ITSM] #{title}", detail) }
    end

    def problems
      [database_backup, extra_backup, restore_test, disk, *certificates].compact
    end

    def ensure_scheduler!
      Scheduler.create_or_update(
        name: 'Geimser: vigilar respaldos, disco y certificados', method: 'GeimserHealthWatch.run',
        period: 1.hour, prio: 2, active: true, updated_by_id: 1, created_by_id: 1
      )
    end

    def database_backup
      latest = Dir.glob("#{BACKUP_DIR}/*_zammad_db.psql.gz").max_by { |path| File.mtime(path) }
      return ['No hay respaldo de la base de datos', "No se encontro ninguno en #{BACKUP_DIR}."] if latest.nil?
      return if File.mtime(latest) > BACKUP_MAX_AGE.ago && File.size(latest) > 100.kilobytes

      ['El respaldo de la base de datos esta atrasado o vacio', "Ultimo: #{File.basename(latest)}, #{File.size(latest)} bytes, #{File.mtime(latest)}."]
    end

    def extra_backup
      stale_stamp('geimser-extra.ok', BACKUP_MAX_AGE, 'El respaldo de MeshCentral y la configuracion esta atrasado')
    end

    def restore_test
      stale_stamp('geimser-restauracion.ok', RESTORE_MAX_AGE, 'La prueba de restauracion no se ha completado')
    end

    def disk
      used = Open3.capture2('df', '-P', '/opt/zammad/storage').first.lines.last.to_s[/(\d+)%/, 1].to_i
      ['El disco del servidor se esta llenando', "Uso actual: #{used}%."] if used >= DISK_LIMIT
    end

    def certificates
      [ENV['ZAMMAD_FQDN'], ENV['MESH_HOSTNAME']].compact_blank.reject { |host| host.start_with?('localhost') }.map do |host|
        days = ((certificate_expiry(host) - Time.now) / 1.day).floor
        ["El certificado de #{host} vence pronto", "Quedan #{days} dias."] if days < CERT_MIN_DAYS
      rescue StandardError => e
        ["No se pudo revisar el certificado de #{host}", "#{e.class}: #{e.message}"]
      end
    end

    private

    # Los scripts del servidor dejan esta marca solo cuando terminan bien.
    def stale_stamp(name, max_age, title)
      path = "#{BACKUP_DIR}/#{name}"
      return if File.exist?(path) && File.mtime(path) > max_age.ago

      [title, File.exist?(path) ? "Ultima vez: #{File.mtime(path)}." : 'Todavia no hay ninguna ejecucion correcta.']
    end

    def certificate_expiry(host)
      Timeout.timeout(15) do
        socket = OpenSSL::SSL::SSLSocket.new(TCPSocket.new(host, 443))
        socket.hostname = host
        socket.connect
        socket.peer_cert.not_after
      ensure
        socket&.close
      end
    end

    def open_ticket(title, detail)
      closed = Ticket::State.by_category_ids(:closed)
      return if Ticket.where(title: title).where.not(state_id: closed).exists?

      group = Group.find_by(name: ENV['GEIMSER_ALERT_GROUP'].presence || 'Users') || Group.where(active: true).order(:id).first
      UserInfo.current_user_id = 1
      ticket = Ticket.create!(
        title: title, group: group, customer_id: 1, state: Ticket::State.find_by(name: 'new'),
        priority: Ticket::Priority.find_by(name: '3 high') || Ticket::Priority.order(:id).last
      )
      Ticket::Article.create!(
        ticket: ticket, body: detail, content_type: 'text/plain', internal: true,
        type: Ticket::Article::Type.find_by(name: 'note'), sender: Ticket::Article::Sender.find_by(name: 'System')
      )
    end
  end
end

Rails.application.config.after_initialize do
  GeimserHealthWatch.ensure_scheduler!
rescue StandardError => e
  Rails.logger.warn("Geimser health watch setup skipped: #{e.class}: #{e.message}")
end
