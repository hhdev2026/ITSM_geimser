# Busca cuentas activas que todavia usan una clave que estuvo publicada.
# Compara contra el hash guardado; no inicia sesion ni muestra claves.
#
#   entrada estandar: CSV con columnas login y password (login "*" = todas)
#   APLICAR=1: invalida esas claves y cierra las sesiones de esas cuentas
require 'csv'

rows = CSV.parse($stdin.read.force_encoding('UTF-8').delete_prefix("\uFEFF"), headers: true)
by_login = rows.reject { |row| row['login'] == '*' }.to_h { |row| [row['login'].to_s.downcase, row['password']] }
common = rows.select { |row| row['login'] == '*' }.map { |row| row['password'] }

matches = User.where(active: true).where.not(password: [nil, '']).select do |user|
  ([by_login[user.login.to_s.downcase]] + common).compact.any? { |password| PasswordHash.verified?(user.password, password) }
end

UserInfo.current_user_id = 1
puts "cuentas activas: #{User.where(active: true).count}, con clave publicada: #{matches.size}"
matches.each do |user|
  puts [user.id, user.login, user.roles.map(&:name).join('/'), "ultimo ingreso: #{user.last_login&.to_date || 'nunca'}"].join(' | ')
  next if ENV['APLICAR'] != '1'

  user.update!(password: "#{SecureRandom.alphanumeric(28)}aaAA1!")
  Session.where(persistent: [true, nil]).find_each { |session| session.destroy if session.data['user_id'] == user.id }
end
