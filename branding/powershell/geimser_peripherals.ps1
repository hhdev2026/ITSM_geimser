# Inventario de pantallas y perifericos conectados. Solo lee informacion de Windows.
# GeimserMeshCmdb lo envia al agente en una sola linea: cada sentencia termina en ';' y los comentarios van en lineas propias.
$ErrorActionPreference='SilentlyContinue';
$ProgressPreference='SilentlyContinue';
function T($a){ if($a){ (-join ($a | Where-Object { $_ -gt 0 } | ForEach-Object { [char]$_ })).Trim() } };
$con=@{}; Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorConnectionParams | ForEach-Object { $con[$_.InstanceName]=[string]$_.VideoOutputTechnology };
$dim=@{}; Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorBasicDisplayParams | ForEach-Object { $dim[$_.InstanceName]=[math]::Round([math]::Sqrt([math]::Pow($_.MaxHorizontalImageSize,2)+[math]::Pow($_.MaxVerticalImageSize,2))/2.54,1) };
$mon=@(Get-CimInstance -Namespace root\wmi -ClassName WmiMonitorID | Where-Object { $_.Active } | ForEach-Object { @{ name=[string](T $_.UserFriendlyName); maker=[string](T $_.ManufacturerName); serial=[string](T $_.SerialNumberID); year=$_.YearOfManufacture; inches=$dim[$_.InstanceName]; connection=$con[$_.InstanceName] } });
$cls='Keyboard','Mouse','Camera','Image','AudioEndpoint','Biometric','SmartCardReader','WPD','DiskDrive','Bluetooth';
$all=@(Get-CimInstance Win32_PnPEntity -Filter 'Present=TRUE' | Where-Object { $cls -contains $_.PNPClass });
$dev=@($all | Where-Object { $_.PNPClass -ne 'DiskDrive' -or $_.PNPDeviceID -like 'USBSTOR*' } | Where-Object { $_.PNPClass -ne 'Bluetooth' -or $_.PNPDeviceID -like 'BTHENUM\DEV_*' -or $_.PNPDeviceID -like 'BTHLE\DEV_*' } | ForEach-Object { $id=$_.PNPDeviceID; $bus=$null; $p=$id; for($i=0; $i -lt 4 -and $p -and -not $bus -and $id -match '^(HID|USB)\\'; $i++){ if($p -like 'USB\*'){ $bus=(Get-PnpDeviceProperty -InstanceId $p -KeyName DEVPKEY_Device_BusReportedDeviceDesc).Data }; $p=(Get-PnpDeviceProperty -InstanceId $p -KeyName DEVPKEY_Device_Parent).Data; if($p -like 'USB\ROOT*' -or $p -like 'PCI*' -or $p -like 'ACPI*'){ $p=$null } }; @{ type=$_.PNPClass; name=$_.Name; product=$bus; maker=$_.Manufacturer; id=$id } });
$prn=@(Get-CimInstance Win32_Printer | Where-Object { $_.PortName -notmatch '^(PORTPROMPT:|SHRFAX:|nul:|XPSPort:|Microsoft\.)' -and $_.Name -notmatch 'PDF|XPS|OneNote|Fax|AnyDesk|RustDesk' } | ForEach-Object { @{ name=$_.Name; driver=$_.DriverName; port=$_.PortName; default=$_.Default } });
$json=ConvertTo-Json -Compress -Depth 4 @{ monitors=$mon; devices=$dev; printers=$prn };
[Console]::Out.WriteLine('GEIMSER-INI:'+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))+':GEIMSER-FIN');
