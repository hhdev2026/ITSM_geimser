# Comprueba GeimserAssetPeripherals sin levantar Rails, sin base de datos y sin
# contactar a ningun equipo. Desde la raiz del repositorio:
#
#   bundle exec ruby scripts/check_asset_peripherals.rb
require 'active_support/all'
require 'active_record'

root = File.expand_path('..', __dir__)
%w[
  branding/controllers/geimser_mesh_login_controller.rb
  branding/routes/geimser_mesh_login.rb
].each { |file| RubyVM::InstructionSequence.compile_file(File.join(root, file)) }

load File.join(root, 'branding/initializers/geimser_asset_peripherals.rb')
GeimserAssetPeripherals.send(:remove_const, :SCRIPT_PATH)
GeimserAssetPeripherals.const_set(:SCRIPT_PATH, File.join(root, 'branding/powershell/geimser_peripherals.ps1'))

def check(label, actual, expected)
  abort "FALLO #{label}\n  esperado: #{expected.inspect}\n  obtenido: #{actual.inspect}" unless actual == expected
  puts "ok #{label}"
end

data = GeimserAssetPeripherals.normalize(
  'monitors' => [
    { 'name' => 'LG IPS WSXGA', 'maker' => 'GSM', 'serial' => '441838', 'year' => 2015, 'inches' => 19.4, 'connection' => '5' },
    { 'name' => nil, 'maker' => 'AUO', 'serial' => '0', 'year' => 2020, 'inches' => 13.9, 'connection' => '2147483648' },
  ],
  # PowerShell entrega un objeto suelto cuando hay un solo elemento.
  'printers' => { 'name' => 'Brother', 'port' => 'USB001', 'default' => true },
  'devices'  => [
    { 'type' => 'Mouse', 'name' => 'Mouse compatible con HID', 'product' => 'USB Optical Mouse', 'id' => 'HID\\1' },
    { 'type' => 'Mouse', 'name' => 'Mouse compatible con HID', 'product' => 'USB Optical Mouse', 'id' => 'HID\\2' },
    { 'type' => 'AudioEndpoint', 'name' => "Mic\u0000ro", 'product' => nil, 'id' => 'SWD\\MMDEVAPI\\{0.0.1.00000000}.{A}' },
    { 'type' => 'Keyboard', 'name' => nil, 'product' => {}, 'id' => 'HID\\3' },
  ],
)
check 'pantallas', data[:monitors], [
  { name: 'LG IPS WSXGA', maker: 'LG', serial: '441838', year: 2015, inches: 19.4, connection: 'HDMI' },
  { name: 'Pantalla del equipo', maker: 'AUO', year: 2020, inches: 13.9, connection: 'Integrada' },
]
check 'perifericos sin repetidos ni vacios', data[:devices], [
  { type: 'Micrófono', name: 'Micro' }, { type: 'Mouse', name: 'USB Optical Mouse' }
]
check 'impresora unica', data[:printers], [{ name: 'Brother', port: 'USB001', default: true }]
check 'respuesta vacia', GeimserAssetPeripherals.normalize({}), { monitors: [], devices: [], printers: [] }
check 'script en una linea', [GeimserAssetPeripherals.script.include?("\n"), GeimserAssetPeripherals.script.include?('# ')], [false, false]
