# Monitor de correo

Seccion del ITSM (`#mail-monitor`, menu lateral "Monitor de correo") que muestra el estado de entrega de los correos de `geimser.cl`: cuantos se entregaron, cuantos no llegaron y por que, cuales siguen en reintento, envios por dia y por cuenta, con el detalle de cada correo y la respuesta del servidor destino.

Los datos vienen del monitor de correos instalado en el hosting cPanel (`https://monitor.geimser.cl/`), que cada 5 minutos lee el registro de entregas de cPanel y lo guarda en SQLite. El ITSM no habla con cPanel: consulta la API JSON del monitor (`api.php`) desde el servidor, asi el token nunca llega al navegador.

Solo el rol con permiso `admin` ve y usa la seccion (mismo RBAC que los demas modulos Geimser).

## Variables

```env
GEIMSER_MAIL_MONITOR_URL=https://monitor.geimser.cl/api.php
GEIMSER_MAIL_MONITOR_TOKEN=token_de_al_menos_24_caracteres
```

`GEIMSER_MAIL_MONITOR_TOKEN` debe ser igual a `api_token` en el `config.php` del monitor (hosting: `public_html/monitor.geimser.cl/config.php`). Si no coinciden, la seccion muestra "El monitor de correos rechazo el token". Para generar uno:

```bash
openssl rand -hex 24
```

Despues de cambiar el `.env`, recrea el contenedor de Zammad (`docker compose up -d`).

## Rutas

- `#mail-monitor`: pantalla interna autenticada.
- `GET /api/mail-monitor`: resumen (KPIs, causas, dias, cuentas y una pagina de correos). Filtros: `desde`, `hasta` (AAAA-MM-DD), `dir` (`enviado`, `recibido`, `todos`), `estado` (`nollegaron`, `defer`, `success`, `inprogress`), `causa`, `remitente`, `q`, `p`.
- `POST /api/mail-monitor/sync`: pide al monitor que sincronice ahora con cPanel.
- `GET /api/mail-monitor/export`: CSV para Excel con los mismos filtros.

## Archivos

- `branding/controllers/geimser_mail_monitor_controller.rb`: proxy autenticado hacia la API del monitor.
- `branding/routes/geimser_mail_monitor.rb`: rutas `/api/mail-monitor*`.
- `branding/geimser.js` (bloque "Monitor de correo") y `branding/geimser.css` (bloque "Monitor de correo"): pantalla y acceso en el menu lateral.
- En el monitor (repositorio `atlaslead/monitor-correos`): `api.php`.

El reporte diario por correo (lunes a viernes, 07:00) lo sigue enviando el monitor desde el hosting; no depende del ITSM.
