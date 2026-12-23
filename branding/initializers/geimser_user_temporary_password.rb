# frozen_string_literal: true

# Cuando un administrador asigna una clave a otra persona, esa clave es temporal:
# la persona debe cambiarla al entrar. No existe una clave comun; el formulario
# de usuarios ofrece generar una distinta cada vez.
module GeimserUserTemporaryPassword
  PREFERENCE_KEY = 'geimser_must_change_password'
  MESSAGE = 'Debes cambiar tu clave temporal antes de continuar. Entra desde un computador para hacerlo.'

  # Lo unico permitido mientras la clave siga siendo temporal.
  ALLOWED = {
    'users'    => %w[me password_change],
    'sessions' => %w[show create destroy],
  }.freeze

  def self.pending?(user)
    [true, 'true', 1].include?(user&.preferences&.[](PREFERENCE_KEY))
  end

  # El aviso de la pagina se puede saltar; esta comprobacion no. Los tokens de
  # integraciones no dependen de la clave y siguen funcionando.
  module AuthenticationPatch
    private

    def authentication_check_prerequesits(user, auth_type)
      if %w[session basic_auth].include?(auth_type) && GeimserUserTemporaryPassword.pending?(user) &&
         GeimserUserTemporaryPassword::ALLOWED[controller_name].to_a.exclude?(action_name)
        # GraphQL (version movil) ignora Forbidden y seguiria con la sesion.
        raise Exceptions::NotAuthorized, GeimserUserTemporaryPassword::MESSAGE if controller_name == 'graphql'

        raise Exceptions::Forbidden, GeimserUserTemporaryPassword::MESSAGE
      end

      super
    end
  end

  module CablePatch
    private

    def find_verified_user
      user = super
      GeimserUserTemporaryPassword.pending?(user) ? nil : user
    end
  end

  module UsersControllerPatch
    def create_internal
      super.tap do
        geimser_require_password_change(geimser_created_user) if response.status.to_i == 201 && params[:password].present?
      end
    end

    def update
      super.tap do
        if response.status.to_i == 200 && params[:password].present? && params[:id].to_i != current_user&.id
          geimser_require_password_change(User.find_by(id: params[:id]))
        end
      end
    end

    # Nadie puede quitarse la obligacion editando sus preferencias.
    def preferences
      params.delete(GeimserUserTemporaryPassword::PREFERENCE_KEY)
      super
    end

    def password_change
      super.tap do
        geimser_clear_password_change_requirement(current_user) if response.status.to_i == 200
      end
    end

    # Con el enlace de recuperacion la persona elige su propia clave.
    def password_reset_verify
      user = User.by_reset_token(params[:token]) if params[:password].present?
      super.tap do
        geimser_clear_password_change_requirement(user) if user && response.status.to_i == 200
      end
    end

    private

    def geimser_require_password_change(user)
      return if user.blank?

      user.preferences = (user.preferences.presence || {}).merge(
        GeimserUserTemporaryPassword::PREFERENCE_KEY => true,
        'geimser_temporary_password_created_at'      => Time.current.iso8601,
      )
      user.save!
    end

    def geimser_created_user
      payload = JSON.parse(response.body)
      User.find_by(id: payload['id'])
    rescue JSON::ParserError, TypeError
      nil
    end

    def geimser_clear_password_change_requirement(user)
      user = User.find_by(id: user&.id)
      return if user.blank? || !user.preferences[GeimserUserTemporaryPassword::PREFERENCE_KEY]

      user.preferences = user.preferences.merge(
        GeimserUserTemporaryPassword::PREFERENCE_KEY => false,
        'geimser_password_changed_at'                => Time.current.iso8601,
      )
      user.save!
    end
  end
end

Rails.application.config.to_prepare do
  unless UsersController < GeimserUserTemporaryPassword::UsersControllerPatch
    UsersController.prepend GeimserUserTemporaryPassword::UsersControllerPatch
  end
  unless ApplicationController < GeimserUserTemporaryPassword::AuthenticationPatch
    ApplicationController.prepend GeimserUserTemporaryPassword::AuthenticationPatch
  end
  unless ApplicationCable::Connection < GeimserUserTemporaryPassword::CablePatch
    ApplicationCable::Connection.prepend GeimserUserTemporaryPassword::CablePatch
  end
end
