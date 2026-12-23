ARG VERSION=7.0.1-0048
FROM ghcr.io/zammad/zammad:${VERSION}

USER root

# MeshCtrl is used by the ITSM to query agent data and perform the approved
# remote power actions. Keep its runtime inside the Zammad image so it is not
# coupled to Node.js packages installed on the AWS host.
RUN if command -v apt-get >/dev/null 2>&1; then \
      apt-get update && \
      apt-get install -y --no-install-recommends curl nodejs npm && \
      rm -rf /var/lib/apt/lists/*; \
    elif command -v apk >/dev/null 2>&1; then \
      apk add --no-cache curl nodejs npm; \
    else \
      echo 'No supported package manager found to install Node.js.' >&2; exit 1; \
    fi

# Misma version que el servidor MeshCentral de docker-compose.yml. MeshCtrl
# ejecuta ordenes en los equipos, por eso se fija y se comprueba su contenido.
ARG MESHCTRL_VERSION=1.2.5
ARG MESHCTRL_SHA256=7176faea7c69937447ea8483bf8c0ee9a2c6e4e29a417d87a0e6813da1beb071
RUN mkdir -p /opt/geimser-meshctrl && \
    curl --fail --location --retry 3 --silent --show-error \
      "https://raw.githubusercontent.com/Ylianst/MeshCentral/${MESHCTRL_VERSION}/meshctrl.js" \
      --output /opt/geimser-meshctrl/meshctrl.js && \
    echo "${MESHCTRL_SHA256}  /opt/geimser-meshctrl/meshctrl.js" | sha256sum -c - && \
    npm install --prefix /opt/geimser-meshctrl --omit=dev --no-audit --no-fund minimist@1.2.8 ws@8.18.3

ENV GEIMSER_MESHCTRL_PATH=/opt/geimser-meshctrl/meshctrl.js

USER zammad

COPY --chown=zammad:zammad branding/geimser.css /opt/zammad/public/assets/geimser.css
COPY --chown=zammad:zammad branding/geimser.js /opt/zammad/public/assets/geimser.js
COPY --chown=zammad:zammad branding/fonts/ /opt/zammad/public/assets/geimser-fonts/
COPY --chown=zammad:zammad branding/geimser-logo.png /opt/zammad/public/assets/images/geimser-logo.png
COPY --chown=zammad:zammad branding/geimser-logo-mark.png /opt/zammad/public/assets/images/geimser-logo-mark.png
COPY --chown=zammad:zammad branding/geimser-secure-secret-public.css /opt/zammad/public/assets/geimser-secure-secret-public.css
COPY --chown=zammad:zammad branding/layouts/application.html.erb /opt/zammad/app/views/layouts/application.html.erb
COPY --chown=zammad:zammad branding/controllers/geimser_mesh_login_controller.rb /opt/zammad/app/controllers/geimser_mesh_login_controller.rb
COPY --chown=zammad:zammad branding/controllers/geimser_secure_secrets_controller.rb /opt/zammad/app/controllers/geimser_secure_secrets_controller.rb
COPY --chown=zammad:zammad branding/controllers/geimser_mail_monitor_controller.rb /opt/zammad/app/controllers/geimser_mail_monitor_controller.rb
COPY --chown=zammad:zammad branding/jobs/geimser_ticket_closure_mail_job.rb /opt/zammad/app/jobs/geimser_ticket_closure_mail_job.rb
COPY --chown=zammad:zammad branding/jobs/geimser_ticket_resolution_notice_mail_job.rb /opt/zammad/app/jobs/geimser_ticket_resolution_notice_mail_job.rb
COPY --chown=zammad:zammad branding/views/geimser_ticket_closure_mailer/ /opt/zammad/app/views/geimser_ticket_closure_mailer/
COPY --chown=zammad:zammad branding/routes/geimser_mesh_login.rb /opt/zammad/config/routes/zz_geimser_mesh_login.rb
COPY --chown=zammad:zammad branding/routes/geimser_mail_monitor.rb /opt/zammad/config/routes/zz_geimser_mail_monitor.rb
COPY --chown=zammad:zammad branding/initializers/geimser_content_security_policy.rb /opt/zammad/config/initializers/zz_geimser_content_security_policy.rb
COPY --chown=zammad:zammad branding/initializers/geimser_mesh_cmdb.rb /opt/zammad/config/initializers/zz_geimser_mesh_cmdb.rb
COPY --chown=zammad:zammad branding/initializers/geimser_asset_peripherals.rb /opt/zammad/config/initializers/zz_geimser_asset_peripherals.rb
COPY --chown=zammad:zammad branding/initializers/geimser_remote_actions.rb /opt/zammad/config/initializers/zz_geimser_remote_actions.rb
COPY --chown=zammad:zammad branding/initializers/geimser_health_watch.rb /opt/zammad/config/initializers/zz_geimser_health_watch.rb
COPY --chown=zammad:zammad branding/powershell/geimser_peripherals.ps1 /opt/zammad/contrib/geimser/geimser_peripherals.ps1
COPY --chown=zammad:zammad branding/initializers/geimser_rbac.rb /opt/zammad/config/initializers/zz_geimser_rbac.rb
COPY --chown=zammad:zammad branding/initializers/geimser_secure_secrets.rb /opt/zammad/config/initializers/zz_geimser_secure_secrets.rb
COPY --chown=zammad:zammad branding/initializers/geimser_sessions_csrf.rb /opt/zammad/config/initializers/zz_geimser_sessions_csrf.rb
COPY --chown=zammad:zammad branding/initializers/geimser_sessions_login.rb /opt/zammad/config/initializers/zz_geimser_sessions_login.rb
COPY --chown=zammad:zammad branding/initializers/geimser_session_cookie.rb /opt/zammad/config/initializers/zz_geimser_session_cookie.rb
COPY --chown=zammad:zammad branding/initializers/geimser_ticket_closure.rb /opt/zammad/config/initializers/zz_geimser_ticket_closure.rb
COPY --chown=zammad:zammad branding/initializers/geimser_ticket_overviews.rb /opt/zammad/config/initializers/zz_geimser_ticket_overviews.rb
COPY --chown=zammad:zammad branding/initializers/geimser_user_temporary_password.rb /opt/zammad/config/initializers/zz_geimser_user_temporary_password.rb
COPY --chown=zammad:zammad branding/initializers/geimser_email_notifications.rb /opt/zammad/config/initializers/zz_geimser_email_notifications.rb
COPY --chown=zammad:zammad scripts/configure_geimser.rb /opt/zammad/contrib/geimser/configure_geimser.rb
COPY --chown=zammad:zammad scripts/geimser_translations_es.rb /opt/zammad/contrib/geimser/geimser_translations_es.rb

RUN ruby -e 'path = "/opt/zammad/app/controllers/sessions_controller.rb"; source = File.read(path); old = "request.env['\''rack.session.options'\''][:expire_after] = 1.year if params[:remember_me]\n\n    # Mark"; new = "request.env['\''rack.session.options'\''][:expire_after] = 1.year if params[:remember_me]\n\n    current_user_set(user, type)\n\n    # Mark"; raise "Zammad session login patch already applied" if source.include?("current_user_set(user, type)\n\n    # Mark"); raise "Zammad session login patch target not found" unless source.include?(old); File.write(path, source.sub(old, new))'
