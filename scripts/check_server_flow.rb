# Prueba de punta a punta para una instalacion desechable (la usa CI).
# Crea usuarios y tickets: no ejecutar en produccion.
#   rails r check_server_flow.rb
abort 'Solo para CI.' if ENV['GEIMSER_CI'] != '1'

require 'net/http'

HOST = 'zammad-railsserver'.freeze
UserInfo.current_user_id = 1

def call(method, path, login, password, body = nil)
  request = Net::HTTP.const_get(method).new(path, 'Content-Type' => 'application/json')
  request.basic_auth(login, password)
  request.body = body.to_json if body
  Net::HTTP.start(HOST, 3000, read_timeout: 60) { |http| http.request(request) }
end

def check(label, actual, expected)
  abort "FALLO #{label}: esperado #{expected.inspect}, obtenido #{actual.inspect}" unless actual == expected
  puts "ok #{label}"
end

# Sin cache: el cambio lo hace el servidor, en otro proceso.
def pending?(login) = User.uncached { User.find_by(login: login).preferences['geimser_must_change_password'] == true }

admin = 'ci-admin@example.com'
admin_password = SecureRandom.alphanumeric(20) + 'aaAA1!'
person = 'ci-persona@example.com'
temporary = SecureRandom.alphanumeric(20) + 'aaAA1!'
own = SecureRandom.alphanumeric(20) + 'aaAA1!'
User.create!(login: admin, email: admin, firstname: 'CI', lastname: 'Admin', password: admin_password, active: true, roles: Role.where(name: %w[Admin Agent]))

created = call(:Post, '/api/v1/users', admin, admin_password,
               { firstname: 'CI', lastname: 'Persona', email: person, login: person, password: temporary, roles: ['Agent'] })
check('crear usuario', created.code, '201')
check('clave asignada queda como temporal', pending?(person), true)
check('clave temporal no entra a los tickets', call(:Get, '/api/v1/tickets', person, temporary).code, '403')
check('clave temporal no abre equipos remotos', call(:Get, '/geimser/remote/assets', person, temporary).code, '403')
check('clave temporal no entra por GraphQL', call(:Post, '/graphql', person, temporary, { query: '{ currentUser { id } }' }).code, '401')
check('no puede quitarse la obligacion', call(:Put, '/api/v1/users/preferences', person, temporary, { geimser_must_change_password: false }).code, '403')
check('ve sus propios datos', call(:Get, '/api/v1/users/me', person, temporary).code, '200')
check('cambia su clave', call(:Post, '/api/v1/users/password_change', person, temporary, { password_old: temporary, password_new: own }).code, '200')
check('ya no es temporal', pending?(person), false)
check('entra con su clave', call(:Get, '/api/v1/tickets', person, own).code, '200')

id = User.find_by(login: person).id
check('editar el nombre', call(:Put, "/api/v1/users/#{id}", admin, admin_password, { firstname: 'CI2' }).code, '200')
check('editar no la vuelve temporal', pending?(person), false)
check('clave puesta por un administrador', call(:Put, "/api/v1/users/#{id}", admin, admin_password, { password: temporary }).code, '200')
check('vuelve a ser temporal', pending?(person), true)

asset = Struct.new(:mesh_node_id, :name).new('node//ci', 'PC-CI')
GeimserRemoteAction.record(user: User.find_by(login: admin), action: 'shutdown', asset: asset, result: 'ok', ip: '127.0.0.1')
actions = JSON.parse(call(:Get, '/geimser/remote/actions?id=node%2F%2Fci', admin, admin_password).body)['actions']
check('accion remota registrada', actions.map { |action| action.values_at('label', 'user') }, [['Apagó el equipo', admin]])

titles = GeimserHealthWatch.problems.map(&:first)
check('avisa que falta la prueba de restauracion', titles.include?('La prueba de restauracion no se ha completado'), true)
GeimserHealthWatch.run
alerts = Ticket.where('title LIKE ?', '[Alerta ITSM]%').count
check('crea un ticket por aviso', alerts, titles.size)
GeimserHealthWatch.run
check('no repite avisos abiertos', Ticket.where('title LIKE ?', '[Alerta ITSM]%').count, alerts)
check('vigilancia programada', Scheduler.exists?(method: 'GeimserHealthWatch.run', active: true), true)
