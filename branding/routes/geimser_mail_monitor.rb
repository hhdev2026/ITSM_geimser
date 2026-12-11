Rails.application.routes.draw do
  get '/api/mail-monitor', to: 'geimser_mail_monitor#summary'
  post '/api/mail-monitor/sync', to: 'geimser_mail_monitor#sync'
  get '/api/mail-monitor/export', to: 'geimser_mail_monitor#export'
end
